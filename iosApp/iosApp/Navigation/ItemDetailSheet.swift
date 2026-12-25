import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(iOS)
/// Presents the open detail over the tabs. Its own modifier, so opening or
/// closing a detail updates these presentations and not the tab view, which
/// would refresh every tab's title and icon in the frame the detail opens in.
struct ItemDetailPresentationModifier: ViewModifier {
    let router: AppRouter
    /// Links each card's artwork to the detail it opens.
    let zoomNamespace: Namespace.ID

    @Environment(AudioPlaybackStore.self) private var audioStore

    func body(content: Content) -> some View {
        content
            .sheet(
                item: itemDetailBinding(coversWindow: false),
                onDismiss: { router.itemDetailPresentationDidDismiss() }
            ) { presentation in
                itemDetail(presentation, zooms: false)
            }
            .fullScreenCover(
                item: itemDetailBinding(coversWindow: true),
                onDismiss: { router.itemDetailPresentationDidDismiss() }
            ) { presentation in
                if DetailTransitionPolicy.usesZoomTransition || presentation.section != nil {
                    itemDetail(presentation, zooms: true)
                } else {
                    // Keep the originating page visible as the snapshot moves.
                    itemDetail(presentation, zooms: false)
                        .presentationBackground(.clear)
                }
            }
    }

    /// Catalog details cover the window on iPhone and iPad. Request details
    /// stay in a sheet so their single column fits on wide displays.
    private func itemDetailBinding(coversWindow: Bool) -> Binding<AppRouter.ItemDetailPresentation?> {
        func belongsHere(_ presentation: AppRouter.ItemDetailPresentation) -> Bool {
            (presentation.request == nil) == coversWindow
        }
        return Binding(
            get: { router.presentedItemDetail.flatMap { belongsHere($0) ? $0 : nil } },
            set: { newValue in
                // The host the detail just left must not close it as it
                // moves to the other one (see `refitItemDetail`).
                if newValue == nil, let current = router.presentedItemDetail, !belongsHere(current) {
                    return
                }
                router.presentedItemDetail = newValue
            }
        )
    }

    /// Passes the audio store in explicitly. When the iPad app runs on a Mac,
    /// presented content doesn't inherit it, and the detail's audio player
    /// modifier traps reading it as the sheet appears.
    private func itemDetail(_ presentation: AppRouter.ItemDetailPresentation, zooms: Bool) -> some View {
        let activeNamespace = (zooms && DetailTransitionPolicy.usesZoomTransition) ? zoomNamespace : nil
        return ItemDetailSheet(presentation: presentation, router: router, zoomNamespace: activeNamespace)
            .environment(audioStore)
    }
}
#endif

#if os(iOS)
/// The catalog detail: a full-screen cover on iPhone and iPad (Request
/// details stay a sheet). It owns a small nested navigation stack for episode
/// and Cast & Crew hops, while the tab/sidebar navigation underneath remains
/// exactly where the user left it.
private struct ItemDetailSheet: View {
    let presentation: AppRouter.ItemDetailPresentation
    @Bindable var router: AppRouter
    /// Set for the iPhone's full-screen cover, nil for a sheet.
    let zoomNamespace: Namespace.ID?
    @State private var swipeBackController = DetailSwipeBackController()

    var body: some View {
        sheetContent
            .modifier(DetailZoomTransition(
                // With no card to grow from, as for a deep link, the zoom
                // starts from the centre and the drag still closes it.
                sourceID: presentation.zoomSourceID ?? presentation.id,
                namespace: zoomNamespace
            ))
    }

    private var sheetContent: some View {
        NavigationStack(path: $router.itemDetailPath) {
            GeometryReader { geometry in
                let size = pageSize(geometry)
                // Equatable, so the frame settling over the presentation's
                // first passes re-places the page without rebuilding it.
                ItemDetailSheetRoot(
                    presentation: presentation,
                    router: router,
                    swipeBackController: swipeBackController
                )
                    .equatable()
                    .frame(width: size.width, height: size.height)
                    .environment(\.detailPageWidthHint, size.width)
                    .detailSwipeBack(
                        .detail(presentation, usesSystemZoom: zoomNamespace != nil),
                        controller: swipeBackController,
                        onDismiss: router.dismissItemDetail
                    )
            }
                .navigationDestination(for: Route.self) { route in
                    destination(for: route)
                }
                .toolbarBackground(.hidden, for: .navigationBar)
        }
        // The sheet host reserves a bottom safe-area strip for the home
        // indicator. Let the detail surface paint through that strip; the
        // scroll content already owns its own bottom breathing room.
        .ignoresSafeArea(.container, edges: .bottom)
        // A page-sized sheet avoids the narrow form-card treatment on iPad,
        // while the large detent raises the rounded card to the top safe area.
        // A wide, short iPad window gets a sheet as large as the window
        // instead, so the split page has room. These apply to a sheet; an
        // iPhone presents catalog details in a full-screen cover (see
        // `itemDetailBinding`). Nothing is drawn over the source page, so it
        // stays in view behind the card as it is pulled away.
        .presentationSizing(ItemDetailSheetSizing(fillsWindow: presentation.fillsWindow))
        .presentationDetents([.large])
        // Only the root can dismiss the sheet. Nested pages use the system
        // back swipe and leave downward pulls available for refresh.
        .interactiveDismissDisabled(!router.itemDetailPath.isEmpty)
        .modifier(PlayerPresentationModifier(router: router, detailPresentationID: presentation.id))
        .modifier(AudioPlayerPresentationModifier(router: router, detailPresentationID: presentation.id))
        .modifier(ItemDetailRemotePlaybackPresentation(router: router))
        .modifier(MetadataCurationHost(router: router, inDetail: true))
    }

    /// The page's frame: the sheet's container, down through the home
    /// indicator strip. The full-screen cover first lays the page out with
    /// no size at all, as its zoom transition sets up; the page would build
    /// every section at a sliver's width and again a moment later. That
    /// pass gets the size the cover settles at, the window below its top
    /// safe area, so the page lays out once at the size it is drawn.
    private func pageSize(_ geometry: GeometryProxy) -> CGSize {
        let measured = CGSize(
            width: geometry.size.width,
            height: geometry.size.height + geometry.safeAreaInsets.bottom
        )
        guard zoomNamespace != nil, measured.width <= 0 || geometry.size.height <= 0,
              let window = UIApplication.shared.connectedScenes
                  .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return measured }
        return CGSize(
            width: window.bounds.width,
            height: window.bounds.height - window.safeAreaInsets.top
        )
    }

    /// Pages pushed inside the title card (`Route.opensInsideItemDetail`
    /// and the routes `AppRouter.navigate` appends to an open card).
    private func destination(for route: Route) -> some View {
        RouteDestinationView(route) { EmptyView() }
    }
}

/// The page `ItemDetailSheet` opens on. Its closures all lead to `router`,
/// so two values with the same presentation and router draw the same page.
private struct ItemDetailSheetRoot: View, Equatable {
    let presentation: AppRouter.ItemDetailPresentation
    let router: AppRouter
    let swipeBackController: DetailSwipeBackController

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.presentation == rhs.presentation
            && lhs.router === rhs.router
            && lhs.swipeBackController === rhs.swipeBackController
    }

    var body: some View {
        // Close uses the same transition as a completed swipe.
        let close = { swipeBackController.dismiss() }
        if let request = presentation.request {
            RequestDetailView(
                mediaType: request.mediaType,
                tmdbId: request.tmdbId,
                onClose: close
            )
        } else if let section = presentation.section {
            SectionCatalogView(target: section, onClose: close)
        } else if let boxSet = presentation.boxSet {
            BoxSetDetailView(id: boxSet.id, libraryId: boxSet.libraryId, onClose: close)
        } else {
            ItemDetailView(
                contentId: presentation.contentId,
                libraryId: presentation.libraryId,
                onClose: close,
                resumeContext: presentation.resumeContext,
                // Unfolding the iPhone Duo rebuilds the detail (see
                // `refitItemDetail`); it reopens on this selection.
                onSeriesSelection: router.itemDetailSeriesSelectionDidChange,
                editionId: presentation.editionId,
                onEditionSelection: router.itemDetailEditionSelectionDidChange
            )
        }
    }
}

/// Grows the detail out of the card that opened it. The same transition
/// lets a drag carry it away and back into that card.
private struct DetailZoomTransition: ViewModifier {
    let sourceID: UUID
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if DetailTransitionPolicy.usesZoomTransition, let namespace {
            content.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            content
        }
    }
}

/// `.page` normally; the whole window when `fillsWindow`. iPadOS keeps the
/// sheet inside the window, so an unbounded proposal fills it.
private struct ItemDetailSheetSizing: PresentationSizing {
    let fillsWindow: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        fillsWindow ? .infinity : PagePresentationSizing.page.proposedSize(for: root, context: context)
    }
}
#endif

extension View {
    /// Marks card artwork as the place its detail card grows out of and
    /// shrinks back into. Pass the same `id` to `presentItemDetail`. Does
    /// nothing where details are pushed instead (Apple TV, Mac).
    @ViewBuilder
    func detailZoomSource(_ id: UUID) -> some View {
        #if os(iOS)
        modifier(DetailZoomSource(id: id))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct DetailZoomSource: ViewModifier {
    let id: UUID
    @Environment(\.detailZoomNamespace) private var namespace

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedTransitionSource(id: id, in: namespace)
        } else if !DetailTransitionPolicy.usesZoomTransition {
            content.background(DetailArtworkAnchor(id: id).id(id))
        } else {
            content
        }
    }
}

/// Resolve the artwork only when releasing a drag. Reading its frame then
/// accounts for folding and resizing without tracking every scrolling card.
struct DetailArtworkAnchor: UIViewRepresentable {
    let id: UUID
    private static let views = NSMapTable<NSUUID, UIView>.strongToWeakObjects()

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        Self.views.setObject(view, forKey: id as NSUUID)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func frame(for id: UUID, in window: UIWindow) -> CGRect? {
        guard let view = views.object(forKey: id as NSUUID), view.window === window else { return nil }
        let frame = view.convert(view.bounds, to: window)
        guard !frame.isEmpty, window.bounds.intersects(frame) else { return nil }
        return frame
    }
}
#endif
