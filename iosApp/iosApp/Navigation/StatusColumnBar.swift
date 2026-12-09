#if os(iOS)
import SwiftUI

/// The iPhone Duo's folded screen shows the time and connection status in a
/// column down one side instead of across the top. The window reports that
/// column as a wide safe-area inset on one side only, which no other iPhone
/// or iPad window does: portrait phones and iPads inset neither side, and
/// landscape phones inset both. The top inset doesn't decide it: a page in
/// the column's window gains one when it shows a navigation bar.
///
/// Builds against an SDK older than iOS 27.1 run letterboxed on that screen
/// and never see the column, so they keep the bottom tab bar.
struct StatusColumnLayout: Equatable {
    let edge: HorizontalEdge
    let width: CGFloat

    /// A narrower side inset is a rounded corner or sensor housing, not a
    /// column wide enough for navigation.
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

    /// The bottom bar's capacity: past five destinations, the fifth slot
    /// becomes More, as it does in the system tab bar.
    static let maximumSlots = 5

    /// The page side the column sits on.
    var edgeSet: Edge.Set { edge == .leading ? .leading : .trailing }

    /// Content margins for a horizontal rail that bleeds under the status
    /// column: the page side keeps `gutter`, while the column side adds the
    /// column's width so the last card can still scroll clear of the glass rail.
    func railContentMargins(gutter: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        switch edge {
        case .leading:
            (leading: gutter + width, trailing: gutter)
        case .trailing:
            (leading: gutter, trailing: gutter + width)
        }
    }

    /// The system centers the time, connection status, and its own vertical
    /// bar this far from the column's page-side edge, under the front
    /// camera rather than mid-column: 6pt toward the page in the folded
    /// iPhone Duo's 84pt column. Measured from the page side, it holds in a
    /// sheet inset from the screen edge too.
    static let axisInset: CGFloat = 36

    static func split<Item>(_ items: [Item]) -> (primary: [Item], overflow: [Item]) {
        guard items.count > maximumSlots else { return (items, []) }
        let primaryCount = maximumSlots - 1
        return (Array(items.prefix(primaryCount)), Array(items.dropFirst(primaryCount)))
    }
}

/// Where the system draws the time and connection status on the open iPhone
/// Duo, which has no status bar strip: a pill in the top-trailing corner in
/// portrait, the time stacked over the connection ring in landscape. The
/// window still reports a full status-bar-height top inset, which left an
/// empty strip above every root page's header.
///
/// Root pages instead put their header row in the band beside the status
/// area. The shell publishes the band as `\.systemStatusBand` (nil in every
/// other window: the folded screen, standard iPhones, iPad, Mac) and gives
/// each root page with its own header `systemStatusBandPage()`; a page's
/// header row then adopts `systemStatusBandHeaderRow()`:
///
///     HStack { title; Spacer(); TabTopBarActions(...) }
///         .systemStatusBandHeaderRow()        // ends left of the status area
///         .padding(.horizontal, SiloTheme.padding)
///         .padding(.top, SiloTheme.smallPadding)
///
/// A page that pads its content by its header's height (instead of placing
/// the header in a top safe-area inset) reads `headerRunway` for that height.
struct SystemStatusBand: Equatable {
    /// The status area in window points, with a little margin around the
    /// glyphs. Its position is the system's; nothing reports it, so
    /// `openDuo(windowSize:)` carries the measured values.
    let statusFrame: CGRect
    /// The window's width, so a row placed relative to the window's
    /// trailing edge can be compared with `statusFrame`.
    let windowWidth: CGFloat

    /// Room kept between a header row and the status area beside it.
    static let horizontalClearance: CGFloat = 8
    /// Room kept between the status area and the content below it.
    static let verticalClearance: CGFloat = 4
    /// The height of a root header row: the shared icon buttons' hit size.
    static let rowHeight: CGFloat = SiloTheme.topBarIconHitSize
    /// Root headers sit this far below the page's top safe area.
    static let rowTopPadding: CGFloat = SiloTheme.smallPadding
    /// The part of the status area a header row lines up with: the line
    /// holding the time.
    private static let alignedHeight: CGFloat = 52

    init(statusFrame: CGRect, windowWidth: CGFloat) {
        self.statusFrame = statusFrame
        self.windowWidth = windowWidth
    }

    /// The open iPhone Duo's status area for a window of `windowSize`
    /// (669 x 951pt portrait, 951 x 669pt landscape). Measured on the
    /// simulator: the portrait pill's glyphs span x 552-641, y 27-68; the
    /// landscape stack's x 882-923, y 34-97. Both sit at a fixed distance
    /// from the trailing edge.
    static func openDuo(windowSize: CGSize) -> SystemStatusBand {
        if windowSize.width > windowSize.height {
            return SystemStatusBand(statusFrame: CGRect(
                x: windowSize.width - 79, y: 24, width: 62, height: 80
            ), windowWidth: windowSize.width)
        }
        return SystemStatusBand(statusFrame: CGRect(
            x: windowSize.width - 123, y: 22, width: 100, height: 50
        ), windowWidth: windowSize.width)
    }

    /// Where a header row's top goes, in window points: centred on the
    /// line holding the time.
    var rowTop: CGFloat {
        statusFrame.minY + max(0, (min(statusFrame.height, Self.alignedHeight) - Self.rowHeight) / 2)
    }

    /// The top safe-area inset root pages get in place of the window's, so a
    /// header row `rowTopPadding` below it lands on `rowTop`.
    var pageTopInset: CGFloat {
        rowTop - Self.rowTopPadding
    }

    /// The height, below `pageTopInset`, a root header takes before the page
    /// content starts: the row with its paddings, or more where the status
    /// area reaches lower (the landscape stack), so no content starts under it.
    var headerRunway: CGFloat {
        max(
            Self.rowTopPadding + Self.rowHeight + SiloTheme.smallPadding,
            statusFrame.maxY + Self.verticalClearance - pageTopInset
        )
    }

    /// Padding a header row whose outer trailing edge sits at `maxX` (window
    /// points) needs on that side to end left of the status area.
    func trailingInset(forEdgeAt maxX: CGFloat) -> CGFloat {
        max(0, maxX - (statusFrame.minX - Self.horizontalClearance))
    }

    /// Padding a header row whose bottom sits at `maxY` (window points)
    /// needs below it so content under the header starts below the status
    /// area. The header's own `SiloTheme.smallPadding` below the row counts
    /// toward it.
    func bottomExtension(forRowBottomAt maxY: CGFloat) -> CGFloat {
        max(0, statusFrame.maxY + Self.verticalClearance - SiloTheme.smallPadding - maxY)
    }

    /// The trailing and bottom padding of a header row placed in a root
    /// page: its outer trailing edge `trailingGap` points in from the page's
    /// trailing edge, which is `pageTrailingSafeArea` points from the
    /// window's, and its bottom at `rowBottom` (window points). The
    /// horizontal inputs hold still while the navigation stack slides a
    /// page in or out, where window x positions move. Rounded up to whole
    /// points.
    func headerRowPadding(
        trailingGap: CGFloat,
        rowBottom: CGFloat,
        pageTrailingSafeArea: CGFloat
    ) -> (trailing: CGFloat, bottom: CGFloat) {
        let edge = windowWidth - pageTrailingSafeArea - trailingGap
        return (
            trailingInset(forEdgeAt: edge).rounded(.up),
            bottomExtension(forRowBottomAt: rowBottom).rounded(.up)
        )
    }

    /// The coordinate space `systemStatusBandPage()` gives its page, which
    /// header rows measure themselves in.
    static let pageCoordinateSpace = "SystemStatusBandPage"
}

extension View {
    /// Moves a root page's top safe area up to the system status band, so
    /// its header row sits beside the status area instead of below it.
    /// No-op outside the open iPhone Duo. Apply to the page, outside its
    /// header inset; pushed pages with a system navigation bar keep theirs.
    func systemStatusBandPage(isEnabled: Bool = true) -> some View {
        modifier(SystemStatusBandPageModifier(isEnabled: isEnabled))
    }

    /// Keeps a root page's header row clear of the system status area: it
    /// ends left of it, and in landscape, where the status area is taller
    /// than the row, it reserves room below so the content under the header
    /// starts below the status area. Apply to the row itself, inside the
    /// page's horizontal and vertical padding, in a page that has
    /// `systemStatusBandPage()`, which the row measures itself against.
    /// No-op outside the open iPhone Duo.
    func systemStatusBandHeaderRow() -> some View {
        modifier(SystemStatusBandHeaderRowModifier())
    }
}

private struct SystemStatusBandPageModifier: ViewModifier {
    let isEnabled: Bool
    @Environment(\.systemStatusBand) private var band
    @Environment(\.layoutDirection) private var layoutDirection
    /// The safe area between the page and the window's physical right edge,
    /// for the header rows inside it. Changes only with the window.
    @State private var trailingSafeArea: CGFloat = 0

    func body(content: Content) -> some View {
        // Always the same structure, so the page keeps its state when the
        // band comes and goes (folding, unfolding).
        let inset = isEnabled ? band?.pageTopInset : nil
        let isRightToLeft = layoutDirection == .rightToLeft
        content
            .environment(\.systemStatusBandPageTrailingSafeArea, trailingSafeArea)
            .safeAreaPadding(.top, inset ?? 0)
            .ignoresSafeArea(.container, edges: inset == nil ? [] : .top)
            // Measured only with a band, so other windows store nothing.
            .onGeometryChange(for: CGFloat.self) { proxy in
                guard inset != nil else { return 0 }
                return (isRightToLeft ? proxy.safeAreaInsets.leading : proxy.safeAreaInsets.trailing).rounded()
            } action: { newValue in
                guard newValue != trailingSafeArea else { return }
                trailingSafeArea = newValue
            }
            .coordinateSpace(.named(SystemStatusBand.pageCoordinateSpace))
    }
}

/// Where a header row sits, in whole points.
private struct HeaderRowPlacement: Equatable {
    /// From the row's outer trailing edge to its page's.
    var trailingGap: CGFloat
    /// The row's bottom in the window.
    var rowBottom: CGFloat
}

private struct SystemStatusBandHeaderRowModifier: ViewModifier {
    @Environment(\.systemStatusBand) private var band
    @Environment(\.systemStatusBandPageTrailingSafeArea) private var pageTrailingSafeArea
    @Environment(\.layoutDirection) private var layoutDirection
    /// The horizontal edge is measured in the page rather than the window,
    /// so a page the navigation stack is sliding in or out reads the same
    /// value as one at rest; pushes never move a page vertically. Rounded,
    /// so sub-point layout changes never write it.
    @State private var placement: HeaderRowPlacement?

    func body(content: Content) -> some View {
        let padding = band.flatMap { band in
            placement.map {
                band.headerRowPadding(
                    trailingGap: $0.trailingGap,
                    rowBottom: $0.rowBottom,
                    pageTrailingSafeArea: pageTrailingSafeArea
                )
            }
        }
        // Always the same structure, so the row keeps its state when the
        // band comes and goes. The status area is on the physical right in
        // both layout directions.
        content
            .padding(layoutDirection == .rightToLeft ? .leading : .trailing, padding?.trailing ?? 0)
            // The measured edge is the space the row is offered, not the
            // row's own width, so the trailing padding can never move it;
            // the bottom padding is added outside the measurement. A row
            // that wraps with its width only changes the bottom, which
            // feeds nothing back.
            .frame(maxWidth: band == nil ? nil : .infinity)
            // Measured only with a band, so other windows store nothing.
            .onGeometryChange(for: HeaderRowPlacement?.self) { proxy in
                guard band != nil,
                      let page = proxy.bounds(of: .named(SystemStatusBand.pageCoordinateSpace)) else {
                    return nil
                }
                // `page` is in the row's own coordinates: the row spans
                // 0...width.
                return HeaderRowPlacement(
                    trailingGap: (page.maxX - proxy.size.width).rounded(),
                    rowBottom: proxy.frame(in: .global).maxY.rounded()
                )
            } action: { newValue in
                guard newValue != placement else { return }
                placement = newValue
            }
            .padding(.bottom, padding?.bottom ?? 0)
    }
}

extension EnvironmentValues {
    /// The system status band of the open iPhone Duo; nil in every other
    /// window. See `SystemStatusBand`.
    @Entry var systemStatusBand: SystemStatusBand? = nil
    /// Set by `systemStatusBandPage()` for the header rows in its page.
    @Entry var systemStatusBandPageTrailingSafeArea: CGFloat = 0
    /// The status column beside the page, when there is one. Horizontal rails
    /// bleed underneath it, and detail pages keep their controls aligned with it.
    @Entry var statusColumn: StatusColumnLayout? = nil
    /// Set by an expanded sidebar shell (Open iPhone Duo landscape) that
    /// already hosts Search, Remote, and Profile in the sidebar itself, so
    /// root headers don't duplicate them while the sidebar is open.
    @Entry var hidesHeaderTopBarActions: Bool = false
}

/// Navigation for the status column: one clean bottom-anchored Liquid Glass
/// capsule holding up to five destinations (or four plus a More menu), backed
/// by a soft trailing gradient scrim so horizontal rails can bleed edge-to-edge
/// underneath without fighting the icons or the system clock.
///
/// Page actions (Search, Remote, Profile) stay in the page's top header beside
/// the wordmark/title, keeping the column uncluttered and leaving the entire
/// upper half open for the system clock and Live Activities.
struct StatusColumnBar: View {
    let layout: StatusColumnLayout
    let destinations: [MainTabDestination]
    @Binding var selection: MainTabDestinationID

    @Namespace private var selectionNamespace

    /// Top zone of the folded iPhone Duo status column reserved for the
    /// Dynamic Island (including active or stacked Live Activities), silent/
    /// focus indicators, clock, battery, Wi-Fi, and cellular status. Measured
    /// at ~232pt on hardware with a single active Live Activity, leaving
    /// margin for taller or stacked Live Activities while remaining well
    /// below a `.medium` sheet detent (~339pt on the 678pt cover screen).
    ///
    /// Custom status-column controls must anchor to the bottom using
    /// `bottomMargin` instead of pinning below a fixed top offset, and sheets
    /// only widen across the column once their top clears this zone.
    static let systemStatusClearanceTop: CGFloat = 290
    static let bottomMargin: CGFloat = 26
    static let pillWidth: CGFloat = 52
    static let itemHeight: CGFloat = 50
    static let pillVerticalPadding: CGFloat = 4

    /// Maximum height of the bottom-anchored destinations capsule (5 slots).
    static var maxDestinationsHeight: CGFloat {
        CGFloat(StatusColumnLayout.maximumSlots) * itemHeight + pillVerticalPadding * 2
    }

    /// Total vertical footprint measured up from the bottom screen edge
    /// (`284pt` on the `678pt` folded cover screen -> top at `y = 394pt`),
    /// leaving the upper half open for the clock and Live Activities.
    static var maxOccupiedBottomHeight: CGFloat {
        maxDestinationsHeight + bottomMargin
    }

    /// Whether a presented sheet positioned at `sheetTop` (in window
    /// coordinates) sits completely below the folded status column's system
    /// status and Live Activity zone and may widen across the column.
    static func sheetClearsSystemStatus(windowTopInset: CGFloat, sheetTop: CGFloat) -> Bool {
        windowTopInset < 1 && sheetTop >= systemStatusClearanceTop
    }

    var body: some View {
        let (primary, overflow) = StatusColumnLayout.split(destinations)
        ZStack(alignment: .bottom) {
            edgeScrim
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            VStack(spacing: 0) {
                Spacer(minLength: 0)

                VStack(spacing: 0) {
                    ForEach(primary) { destination in
                        destinationButton(destination)
                    }
                    if !overflow.isEmpty {
                        moreMenu(overflow)
                    }
                }
                .padding(.vertical, Self.pillVerticalPadding)
                .frame(width: Self.pillWidth)
                .siloGlass(in: Capsule())
                .animation(.snappy(duration: 0.25), value: selection)
            }
            .padding(.bottom, Self.bottomMargin)
            .statusColumnCentered(layout)
            .frame(maxHeight: .infinity)
        }
        .frame(width: layout.width)
        .frame(maxHeight: .infinity)
    }

    /// Soft edge gradient beneath the translucent rail so cards bleeding past
    /// the safe area glide behind the column with crisp icon legibility.
    private var edgeScrim: some View {
        LinearGradient(
            stops: [
                .init(color: Color.siloPageCanvas.opacity(0.0), location: 0.0),
                .init(color: Color.siloPageCanvas.opacity(0.42), location: 0.45),
                .init(color: Color.siloPageCanvas.opacity(0.78), location: 1.0)
            ],
            startPoint: layout.edge == .trailing ? .leading : .trailing,
            endPoint: layout.edge == .trailing ? .trailing : .leading
        )
    }

    private func destinationButton(_ destination: MainTabDestination) -> some View {
        let isSelected = selection == destination.id
        return Button {
            selection = destination.id
        } label: {
            itemLabel(
                systemImage: isSelected ? destination.selectedIcon : destination.icon,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(destination.title)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private func moreMenu(_ overflow: [MainTabDestination]) -> some View {
        let selectedOverflow = overflow.first { $0.id == selection }
        return Menu {
            Picker(.shellStatusColumnMore, selection: $selection) {
                ForEach(overflow) { destination in
                    Label(destination.title, systemImage: destination.icon)
                        .tag(destination.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            // An overflow destination takes over the More slot's glyph while
            // it is open, so the column always shows where you are.
            itemLabel(
                systemImage: selectedOverflow?.selectedIcon ?? "ellipsis",
                isSelected: selectedOverflow != nil
            )
        }
        .menuStyle(.borderlessButton)
        // Keep the bar's order instead of flipping it toward the button.
        .menuOrder(.fixed)
        .accessibilityLabel(.shellStatusColumnMore)
        .accessibilityValue(selectedOverflow?.title ?? "")
    }

    private func itemLabel(systemImage: String, isSelected: Bool) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloOnSurface.opacity(0.72))
            .frame(width: Self.pillWidth - 8, height: Self.itemHeight - 6)
            .background {
                if isSelected {
                    Capsule()
                        .fill(Color.white.opacity(0.16))
                        .matchedGeometryEffect(id: "selection", in: selectionNamespace)
                }
            }
            .frame(height: Self.itemHeight)
            .contentShape(Rectangle())
    }
}
extension View {
    /// Fills the status column, centered on the same axis as the system's
    /// time and connection status.
    func statusColumnCentered(_ layout: StatusColumnLayout) -> some View {
        frame(width: min(StatusColumnLayout.axisInset * 2, layout.width))
            .frame(width: layout.width, alignment: layout.edge == .trailing ? .leading : .trailing)
    }

    /// Lets a sheet use the full width of the iPhone Duo's folded screen
    /// while its top sits below the time and connection status. The window
    /// keeps the whole column clear, though only its top holds anything.
    func statusColumnSheetWidth() -> some View {
        modifier(StatusColumnSheetWidthModifier())
    }

    /// Lets a horizontal rail extend under the iPhone Duo's folded status
    /// column while adding the column width to that side's scroll margin so
    /// trailing cards can still scroll clear of the glass rail.
    func statusColumnRailBleed(gutter: CGFloat) -> some View {
        modifier(StatusColumnRailBleedModifier(gutter: gutter))
    }
}

private struct StatusColumnRailBleedModifier: ViewModifier {
    let gutter: CGFloat
    @Environment(\.statusColumn) private var statusColumn

    func body(content: Content) -> some View {
        if let statusColumn {
            let margins = statusColumn.railContentMargins(gutter: gutter)
            content
                .contentMargins(.leading, margins.leading, for: .scrollContent)
                .contentMargins(.trailing, margins.trailing, for: .scrollContent)
                .padding(statusColumn.edgeSet, -statusColumn.width)
        } else {
            content
                .contentMargins(.horizontal, gutter, for: .scrollContent)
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
            let clearsStatus = StatusColumnBar.sheetClearsSystemStatus(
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

#if !os(iOS)
import SwiftUI

/// Only the open iPhone Duo has a system status band; elsewhere a page's
/// header keeps its usual place.
extension View {
    func systemStatusBandPage(isEnabled: Bool = true) -> some View { self }
    func systemStatusBandHeaderRow() -> some View { self }
}
#endif
