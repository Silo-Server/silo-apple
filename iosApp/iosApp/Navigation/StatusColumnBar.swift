#if os(iOS)
import SwiftUI

/// Side safe-area inset geometry reported on iPhone Duo poses whose system
/// status or vertical bar sits along one side of the window (folded cover
/// screen and open landscape). Used by full-screen non-tab covers (audio
/// player, detail hero artwork bleed, remote control sheet, and presented
/// sheets that widen below the system status region).
struct StatusColumnLayout: Equatable {
    let edge: HorizontalEdge
    let width: CGFloat

    /// A narrower side inset is a rounded corner or sensor housing, not a
    /// side status column.
    static let minimumWidth: CGFloat = 60

    init?(safeArea: EdgeInsets) {
        if safeArea.leading < 1, safeArea.trailing >= Self.minimumWidth {
            edge = .trailing
            width = safeArea.trailing
        } else if safeArea.trailing < 1, safeArea.leading >= Self.minimumWidth {
            edge = .leading
            width = safeArea.leading
        } else {
            return nil
        }
    }

    /// From the window's own insets. A player that hides the status bar gets
    /// none in its safe area, yet the phone keeps the column's touches.
    init?(window: UIEdgeInsets, direction: LayoutDirection) {
        let rightToLeft = direction == .rightToLeft
        self.init(safeArea: EdgeInsets(
            top: window.top, leading: rightToLeft ? window.right : window.left,
            bottom: window.bottom, trailing: rightToLeft ? window.left : window.right
        ))
    }

    /// iOS measures a corner from the edge of the window, so the safe area is
    /// part of it.
    static func cornerBeyondSafeArea(_ corner: CGFloat, safeArea: CGFloat) -> CGFloat {
        max(0, corner - safeArea)
    }

    /// The page side the column sits on.
    var edgeSet: Edge.Set { edge == .leading ? .leading : .trailing }

    /// Whether the cover display, turned to landscape, has its camera at the
    /// bottom of this column. Its camera is top right when upright, so it ends
    /// up bottom right with the hinge on top (Tent Mode) and top left the
    /// other way round.
    func hasCameraAtBottom(in layoutDirection: LayoutDirection) -> Bool {
        (edge == .trailing) == (layoutDirection == .leftToRight)
    }

    /// The system centers the time, connection status, and its own vertical
    /// bar this far from the column's page-side edge, under the front
    /// camera rather than mid-column.
    static let axisInset: CGFloat = 36

    /// Top zone of the folded iPhone Duo status column reserved for the
    /// Dynamic Island (including active or stacked Live Activities), silent/
    /// focus indicators, clock, battery, Wi-Fi, and cellular status.
    static let systemStatusClearanceTop: CGFloat = 290
    static let bottomMargin: CGFloat = 26
    static let pillWidth: CGFloat = 52

    /// Whether a presented sheet positioned at `sheetTop` (in window
    /// coordinates) sits completely below the folded status column's system
    /// status and Live Activity zone and may widen across the column.
    static func sheetClearsSystemStatus(windowTopInset: CGFloat, sheetTop: CGFloat) -> Bool {
        windowTopInset < 1 && sheetTop >= systemStatusClearanceTop
    }
}

extension EnvironmentValues {
    /// Side safe-area layout published locally by `PhoneDetailPageLayout` so
    /// the hero artwork bleeds behind the vertical bar edge while keeping text
    /// centered over the content column.
    @Entry var statusColumn: StatusColumnLayout? = nil

    /// The edge hosting a native iOS 27.1+ vertical navigation/tab bar, or
    /// `nil` when bars are horizontal (or on SDKs/OS versions before 27.1).
    var siloVerticalToolbarEdge: HorizontalEdge? {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return toolbarVerticalEdge
        }
        #endif
        return nil
    }
}

enum SiloToolbarVisibilityPriority: Equatable {
    case low
    case standard
    case high
}

extension ToolbarContent {
    /// Keeps a toolbar item (such as a wide brand wordmark) in horizontal
    /// navigation bars only so it never enters a narrow vertical trailing bar.
    @ToolbarContentBuilder
    func siloHorizontalOnlyAxis() -> some ToolbarContent {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            self.axisBehavior(.horizontalOnly)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Sets iOS 27.0+ toolbar overflow priority so constrained vertical edge
    /// bars (such as Closed Duo while a Live Activity is active) overflow
    /// lower-priority controls cleanly before hiding primary navigation.
    @ToolbarContentBuilder
    func siloVisibilityPriority(_ priority: SiloToolbarVisibilityPriority) -> some ToolbarContent {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.0, *) {
            switch priority {
            case .low:
                self.visibilityPriority(.low)
            case .standard:
                self.visibilityPriority(.automatic)
            case .high:
                self.visibilityPriority(.high)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Hides the Liquid Glass capsule around a non-interactive brand wordmark
    /// toolbar item on iOS 26+.
    @ToolbarContentBuilder
    func siloHiddenToolbarBackground() -> some ToolbarContent {
        if #available(iOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }

    /// Conditionally hides the Liquid Glass toolbar background (used when a
    /// toolbar item shows its own custom capsule on horizontal bars but adopts
    /// native vertical-bar glass on Duo sidebars).
    @ToolbarContentBuilder
    func siloHiddenToolbarBackgroundIfHorizontal(_ isHorizontal: Bool) -> some ToolbarContent {
        if isHorizontal, #available(iOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

extension View {
    /// On iOS 27.1+ vertical edge bars, compresses toolbar items into native
    /// overflow before shrinking the tab bar when a Live Activity constrains
    /// vertical space.
    @ViewBuilder
    func siloVerticalBarPrefersTabBar() -> some View {
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            self.toolbarVerticalCompressionBehavior(.prefersTabBar)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Applies `.navigationSubtitle` on iOS 26+ when `subtitle` is non-nil.
    @ViewBuilder
    func siloNavigationSubtitle(_ subtitle: LocalizedStringResource?) -> some View {
        if #available(iOS 26.0, *), let subtitle {
            self.navigationSubtitle(Text(subtitle))
        } else {
            self
        }
    }

    /// Fills the status column, centered on the same axis as the system's
    /// time and connection status.
    func statusColumnCentered(_ layout: StatusColumnLayout) -> some View {
        frame(width: min(StatusColumnLayout.axisInset * 2, layout.width))
            .frame(width: layout.width, alignment: layout.edge == .trailing ? .leading : .trailing)
    }

    /// Reports the window's status column, also while the status bar is hidden.
    func onWindowStatusColumnChange(_ action: @escaping (StatusColumnLayout?) -> Void) -> some View {
        background(WindowStatusColumnReader(action: action).allowsHitTesting(false).accessibilityHidden(true))
    }

    /// Reports what iOS keeps free in the window's corners. Read it from a
    /// view that fills the window: iOS relates a corner to the view that asks.
    func onWindowCornersChange(_ action: @escaping (WindowCorners) -> Void) -> some View {
        modifier(WindowCornersReader(action: action))
    }

    /// Lets a sheet use the full width of the iPhone Duo's folded screen
    /// while its top sits below the time and connection status.
    func statusColumnSheetWidth() -> some View {
        modifier(StatusColumnSheetWidthModifier())
    }
}

private struct WindowStatusColumnReader: UIViewRepresentable {
    let action: (StatusColumnLayout?) -> Void
    @Environment(\.layoutDirection) private var direction

    func makeUIView(context: Context) -> Reader { Reader() }

    func updateUIView(_ view: Reader, context: Context) {
        view.action = action
        view.direction = direction
        view.report()
    }

    final class Reader: UIView {
        var action: (StatusColumnLayout?) -> Void = { _ in }
        var direction = LayoutDirection.leftToRight
        private var reported: StatusColumnLayout?
        private let watcher = WindowInsetsWatcher()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            watcher.removeFromSuperview()
            if let window {
                watcher.onChange = { [weak self] in self?.report() }
                watcher.isHidden = true
                watcher.frame = window.bounds
                watcher.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                window.insertSubview(watcher, at: 0)
            }
            report()
        }

        func report() {
            guard let window else { return }
            let column = StatusColumnLayout(window: window.safeAreaInsets, direction: direction)
            guard column != reported else { return }
            reported = column
            DispatchQueue.main.async { [action] in action(column) }
        }
    }
}

/// Hears of the window's own insets. After a turn they change last, and the
/// player's views, which have none while the status is hidden, don't hear it.
private final class WindowInsetsWatcher: UIView {
    var onChange: () -> Void = {}

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onChange()
    }
}

/// The rounded corners of the window on their physical sides, or the status
/// and the camera where an iPhone Duo has them. Widths count from the safe
/// area, heights from the window's edge.
struct WindowCorners: Equatable {
    var upperLeft = CGSize.zero
    var upperRight = CGSize.zero
    var lowerLeft = CGSize.zero
    var lowerRight = CGSize.zero
}

private struct WindowCornersReader: ViewModifier {
    let action: (WindowCorners) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.background {
                Color.clear
                    .onGeometryChange(for: WindowCorners.self) { proxy in
                        let corners = proxy.containerCornerInsets, safeArea = proxy.safeAreaInsets
                        func beyond(_ corner: CGSize, _ inset: CGFloat) -> CGSize {
                            CGSize(width: StatusColumnLayout.cornerBeyondSafeArea(corner.width, safeArea: inset),
                                   height: corner.height.rounded())
                        }
                        return WindowCorners(
                            upperLeft: beyond(corners.topLeading, safeArea.leading),
                            upperRight: beyond(corners.topTrailing, safeArea.trailing),
                            lowerLeft: beyond(corners.bottomLeading, safeArea.leading),
                            lowerRight: beyond(corners.bottomTrailing, safeArea.trailing)
                        )
                    } action: { action($0) }
                    // Leading is then the physical left. Right to left, iOS
                    // also reports no size for some of the corners.
                    .environment(\.layoutDirection, .leftToRight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        } else {
            content
        }
    }
}

private struct StatusColumnSheetWidthModifier: ViewModifier {
    @State private var isWidened = false

    func body(content: Content) -> some View {
        content
            // Lists in the widened sheet lose their trailing margin; give
            // both sides the standard one.
            .contentMargins(.horizontal, isWidened ? 16 : nil, for: .scrollContent)
            .background(StatusColumnSheetWidth(isWidened: $isWidened).allowsHitTesting(false))
    }
}

private struct StatusColumnSheetWidth: UIViewRepresentable {
    @Binding var isWidened: Bool

    func makeUIView(context: Context) -> SheetView { SheetView() }

    func updateUIView(_ view: SheetView, context: Context) {
        view.onWidenedChange = { isWidened = $0 }
    }

    final class SheetView: UIView {
        var onWidenedChange: (Bool) -> Void = { _ in }
        private var isWidened = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            update()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            update()
        }

        /// Cancels the column's inset on every controller from this page up
        /// to the sheet: a navigation stack's page takes the inset from the
        /// window rather than from its parent.
        private func update() {
            guard let window, let controllers = controllersUpToSheet, let sheet = controllers.last else { return }
            let windowInsets = window.safeAreaInsets
            let sheetTop = sheet.view.convert(sheet.view.bounds, to: window).minY
            let clearsStatus = StatusColumnLayout.sheetClearsSystemStatus(
                windowTopInset: windowInsets.top,
                sheetTop: sheetTop
            )
            let cancelsLeft = clearsStatus && windowInsets.left >= StatusColumnLayout.minimumWidth
            let cancelsRight = clearsStatus && windowInsets.right >= StatusColumnLayout.minimumWidth
            for controller in controllers.reversed() {
                var additional = controller.additionalSafeAreaInsets
                let safeArea = controller.view.safeAreaInsets
                additional.left = cancelsLeft ? -(safeArea.left - additional.left) : 0
                additional.right = cancelsRight ? -(safeArea.right - additional.right) : 0
                if additional != controller.additionalSafeAreaInsets {
                    controller.additionalSafeAreaInsets = additional
                }
            }
            let widened = cancelsLeft || cancelsRight
            if widened != isWidened {
                isWidened = widened
                DispatchQueue.main.async { [onWidenedChange] in onWidenedChange(widened) }
            }
        }

        /// This page's controller and its parents, ending with the presented
        /// sheet; nil outside a sheet.
        private var controllersUpToSheet: [UIViewController]? {
            var responder: UIResponder? = self
            while let current = responder, !(current is UIViewController) { responder = current.next }
            guard let nearest = responder as? UIViewController else { return nil }
            let controllers = Array(sequence(first: nearest, next: \.parent))
            return controllers.last?.presentingViewController == nil ? nil : controllers
        }
    }
}
#endif
