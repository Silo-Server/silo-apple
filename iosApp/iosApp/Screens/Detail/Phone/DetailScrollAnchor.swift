#if !os(tvOS)
import SwiftUI

/// Keeps a view of a detail page (the season pills) where the viewer tapped
/// it while the content above it changes height in answer to that tap: a
/// season the library has none of shows no Play or version card, so the hero
/// shrinks, and without this the pills would slide up under the title bar.
///
/// The view's top is read in the scroll content's own coordinates, which
/// only layout moves, so the offset it asks for does not depend on the
/// scroll offset it moves. A hold lasts until the page scrolls other than
/// by its own correction, or `holdDuration` passes; layout changes outside one (the page loading, an
/// overview expanding) move nothing.
@MainActor
@Observable
final class DetailScrollAnchor {
    struct Geometry: Equatable {
        var offset: CGFloat
        var minOffset: CGFloat
        var maxOffset: CGFloat
    }

    /// A content offset the scroll view should move to; a new `id` repeats
    /// a request for the same offset.
    struct Target: Equatable {
        let offset: CGFloat
        let id: Int
    }

    /// Long enough for the selected season's playback details to arrive.
    static let holdDuration: Duration = .seconds(3)
    /// The scroll content's coordinate space, in which the held view's top
    /// is read.
    static let contentSpace = "detail-scroll-anchor-content"

    private(set) var target: Target?

    @ObservationIgnored private var anchorTop: CGFloat?
    @ObservationIgnored private var geometry: Geometry?
    /// Where the held view showed in the visible area when the hold began.
    @ObservationIgnored private var heldViewportTop: CGFloat?
    @ObservationIgnored private var heldUntil: ContinuousClock.Instant?
    /// The offset this hold last asked for, so a repeated layout report
    /// does not ask again; an earlier hold's request does not count.
    @ObservationIgnored private var requestedOffset: CGFloat?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// The viewer acted on the held view: keep it where it shows now.
    func hold() {
        guard let anchorTop, let geometry else { return }
        heldViewportTop = anchorTop - geometry.offset
        heldUntil = now() + Self.holdDuration
        requestedOffset = nil
    }

    /// The page is the viewer's again.
    func release() {
        heldViewportTop = nil
        heldUntil = nil
        requestedOffset = nil
    }

    /// The page starts scrolling. The viewer dragging ends the hold, and
    /// so does any other scroll (a status-bar tap, the keyboard,
    /// VoiceOver) unless it is the anchor's own correction on its way.
    func scrollPhaseChanged(to phase: ScrollPhase) {
        switch phase {
        case .interacting:
            release()
        case .decelerating, .animating:
            if !correcting { release() }
        case .idle, .tracking:
            break
        }
    }

    /// The anchor asked for an offset the page has not reached yet.
    private var correcting: Bool {
        guard let requestedOffset, let geometry else { return false }
        return abs(geometry.offset - requestedOffset) >= 0.5
    }

    /// The held view's top, in the scroll content's coordinates.
    func anchorMoved(to top: CGFloat) {
        anchorTop = top
        correct()
    }

    func scrolled(_ geometry: Geometry) {
        self.geometry = geometry
        correct()
    }

    private func correct() {
        guard let heldViewportTop, let anchorTop, let geometry else { return }
        guard let heldUntil, now() < heldUntil else {
            release()
            return
        }
        let goal = min(max(anchorTop - heldViewportTop, geometry.minOffset), geometry.maxOffset)
        guard abs(goal - geometry.offset) >= 0.5, goal != requestedOffset else { return }
        requestedOffset = goal
        target = Target(offset: goal, id: (target?.id ?? 0) + 1)
    }
}

extension EnvironmentValues {
    /// The detail page scroll view's anchor, nil outside one.
    @Entry var detailScrollAnchor: DetailScrollAnchor? = nil
}

extension View {
    /// On a detail page's vertical scroll view: moves it as its
    /// `DetailScrollAnchor` asks. Put `detailScrollAnchorContent()` on its
    /// content.
    func detailScrollAnchoring() -> some View {
        modifier(DetailScrollAnchoring())
    }

    /// On a detail page scroll view's content: the space the held view is
    /// measured in.
    func detailScrollAnchorContent() -> some View {
        coordinateSpace(name: DetailScrollAnchor.contentSpace)
    }

    /// Reports this view's place to the page's scroll anchor, so a hold
    /// keeps it where it shows.
    func detailScrollAnchorTarget() -> some View {
        modifier(DetailScrollAnchorTarget())
    }
}

private struct DetailScrollAnchoring: ViewModifier {
    @State private var anchor = DetailScrollAnchor()
    @State private var position = ScrollPosition(edge: .top)

    func body(content: Content) -> some View {
        content
            .environment(\.detailScrollAnchor, anchor)
            .scrollPosition($position)
            .onScrollGeometryChange(for: DetailScrollAnchor.Geometry.self) { geometry in
                let minOffset = -geometry.contentInsets.top
                return DetailScrollAnchor.Geometry(
                    offset: geometry.contentOffset.y,
                    minOffset: minOffset,
                    maxOffset: max(
                        minOffset,
                        geometry.contentSize.height + geometry.contentInsets.bottom - geometry.containerSize.height
                    )
                )
            } action: { _, geometry in
                anchor.scrolled(geometry)
            }
            .onScrollPhaseChange { _, phase in
                anchor.scrollPhaseChanged(to: phase)
            }
            .onChange(of: anchor.target) { _, target in
                guard let target else { return }
                position.scrollTo(y: target.offset)
            }
    }
}

private struct DetailScrollAnchorTarget: ViewModifier {
    @Environment(\.detailScrollAnchor) private var anchor

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGFloat.self) { proxy in
            proxy.frame(in: .named(DetailScrollAnchor.contentSpace)).minY
        } action: { top in
            anchor?.anchorMoved(to: top)
        }
    }
}
#endif
