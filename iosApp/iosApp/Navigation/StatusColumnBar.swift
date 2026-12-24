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

    /// Lets a sheet use the full width of the iPhone Duo's folded screen
    /// while its top sits below the time and connection status.
    func statusColumnSheetWidth() -> some View {
        modifier(StatusColumnSheetWidthModifier())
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
