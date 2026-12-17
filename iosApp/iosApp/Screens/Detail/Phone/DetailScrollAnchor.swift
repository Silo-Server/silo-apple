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
/// by its own correction, or `holdDuration` passes; layout changes outside
/// one (the page loading, an overview expanding) move nothing.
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
    /// How far apart two offsets can be and still count as the same.
    private static let tolerance: CGFloat = 0.5

    private(set) var target: Target?

    @ObservationIgnored private var anchorTop: CGFloat?
    @ObservationIgnored private var geometry: Geometry?
    /// Where the held view showed in the visible area when the hold began.
    @ObservationIgnored private var heldViewportTop: CGFloat?
    @ObservationIgnored private var heldUntil: ContinuousClock.Instant?
    /// The offset this hold last asked for, or reached without asking, so a
    /// repeated layout report does not ask again; an earlier hold's request
    /// does not count.
    @ObservationIgnored private var requestedOffset: CGFloat?
    /// The anchor's own scroll that has not landed yet: asked for, or
    /// started moving.
    @ObservationIgnored private var ownScroll: OwnScroll?
    @ObservationIgnored private var lastTargetId = 0
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    private enum OwnScroll {
        case requested, moving
    }

    init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    /// The viewer acted on the held view: keep it where it shows now.
    func hold() {
        guard let anchorTop, let geometry else { return }
        heldViewportTop = anchorTop - geometry.offset
        heldUntil = now() + Self.holdDuration
        // Where the page is now counts as reached, so a scroll report alone
        // (the viewer's scroll, before its phase arrives) asks for nothing.
        requestedOffset = min(max(geometry.offset, geometry.minOffset), geometry.maxOffset)
        ownScroll = nil
    }

    /// The page is the viewer's again; a correction the scroll view has
    /// not acted on yet is dropped.
    func release() {
        heldViewportTop = nil
        heldUntil = nil
        requestedOffset = nil
        ownScroll = nil
        target = nil
    }

    /// The page's scroll phase changed. The viewer dragging ends the hold,
    /// and so does any other scroll (a status-bar tap, the keyboard,
    /// VoiceOver): only the first scroll after the anchor asks for one is
    /// its own, and a scroll that stops short of where the anchor asked
    /// was taken over.
    func scrollPhaseChanged(to phase: ScrollPhase) {
        switch phase {
        case .interacting:
            release()
        case .decelerating, .animating:
            if ownScroll == .requested {
                ownScroll = .moving
            } else {
                release()
            }
        case .idle:
            if ownScroll == .moving { release() }
        case .tracking:
            break
        }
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
        if abs(goal - geometry.offset) < Self.tolerance {
            // Landed, or the page's end stopped the scroll at the goal; a
            // correction the scroll view has not acted on yet would move
            // the view off it.
            requestedOffset = goal
            ownScroll = nil
            target = nil
            return
        }
        // Positions on 3x screens fall on thirds of a point, so the goal
        // worked back out of them can be a hair off the offset requested.
        if let requestedOffset, abs(goal - requestedOffset) < Self.tolerance { return }
        requestedOffset = goal
        ownScroll = .requested
        lastTargetId += 1
        target = Target(offset: goal, id: lastTargetId)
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
