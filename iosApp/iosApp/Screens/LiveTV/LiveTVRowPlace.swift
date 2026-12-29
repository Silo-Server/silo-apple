import SwiftUI

/// Where the rows of a lazy list stand on screen. Rows can arrive or go above
/// them, which must not move them under the viewer's finger. SwiftUI keeps the
/// distance to the top of the list, and so moves them.
@MainActor
@Observable
final class LiveTVRowPlace {
    /// Names the loader above the first row.
    static let earlierRows = "earlier rows"
    /// The viewer has scrolled up to that loader.
    private(set) var reachesEarlierRows = false

    private struct Screen {
        /// Only the scroll view knows this. A row that has left the screen can stay
        /// alive for a while, and thinks it is where it was.
        var visible: Set<String> = []
        /// In the coordinates of the scroll view.
        var frames: [String: CGRect] = [:]
        var size = CGSize.zero

        /// The first of `rows` that is on screen.
        func first(of rows: [String]) -> String? {
            visible.intersection(rows)
                .compactMap { id in frames[id].map { (id: id, frame: $0) } }
                .min { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }?.id
        }

        /// Puts a row back to where it stood.
        func restore(_ id: String, with proxy: ScrollViewProxy) {
            guard let frame = frames[id], size.height > frame.height else { return }
            // This point of the row meets the same point of the scroll view.
            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: frame.minY / (size.height - frame.height)))
        }
    }
    @ObservationIgnored private var screen = Screen()
    /// What was visible one change ago.
    @ObservationIgnored private var lastVisible: Set<String> = []
    /// As it was before the list changed its size. An iPad that turns does that
    /// in steps: first the height, then the width as the sidebar comes or goes.
    @ObservationIgnored private var before: Screen?
    /// Puts back what `before` had on screen.
    @ObservationIgnored private var goBack: (() -> Void)?
    @ObservationIgnored private var settling: Task<Void, Never>?

    fileprivate func show(_ ids: [String]) {
        lastVisible = screen.visible
        screen.visible = Set(ids)
        let reaches = screen.visible.contains(Self.earlierRows)
        if reachesEarlierRows != reaches { reachesEarlierRows = reaches }
    }

    fileprivate func note(_ frame: CGRect, of id: String, in size: CGSize) {
        if screen.size != size {
            if before == nil {
                before = screen
                // The scroll view may have told already which rows it shows now.
                before?.visible.formUnion(lastVisible)
            }
            settling?.cancel()
            settling = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                // Far down, the first time went by a guess of the rows' heights.
                self?.goBack?()
                self?.forgetPlace()
            }
        }
        screen.frames[id] = frame
        screen.size = size
    }

    /// Also when the viewer scrolls: from then on it is where they put it.
    fileprivate func forgetPlace() {
        before = nil
        goBack = nil
    }

    /// The whole row is on screen.
    func shows(_ id: String) -> Bool {
        guard screen.visible.contains(id), let frame = screen.frames[id] else { return false }
        return frame.minY > -1 && frame.maxY < screen.size.height + 1
    }

    /// Puts the first row on screen that is still among `rows` back to where it stood.
    func hold(_ rows: [String], with proxy: ScrollViewProxy) {
        if let id = screen.first(of: rows) { screen.restore(id, with: proxy) }
    }

    /// The width changed, and with it the height of every row above. Keeps
    /// `playing` on screen, or the first row where that was not there.
    func holdAcrossWidths(_ rows: [String], playing: String?, with proxy: ScrollViewProxy) {
        guard let before, let id = before.first(of: playing.map { [$0] } ?? []) ?? before.first(of: rows) else { return }
        goBack = { before.restore(id, with: proxy) }
        goBack?()
    }
}

extension View {
    /// For the scroll view. The stack or grid in it is its `scrollTargetLayout`.
    func keepsRows(_ place: LiveTVRowPlace, of store: LiveTVStore) -> some View {
        onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { place.show($0) }
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { place.forgetPlace() }
                store.rowsMove(phase.isScrolling, in: place)
            }
            .onDisappear { store.rowsMove(false, in: place) }
    }

    /// For every row.
    func noted(in place: LiveTVRowPlace, as id: String) -> some View {
        onGeometryChange(for: [CGRect].self) {
            [$0.frame(in: .scrollView), $0.bounds(of: .scrollView) ?? .zero]
        } action: {
            place.note($0[0], of: id, in: $0[1].size)
        }
    }
}

extension LiveTVStore {
    /// Changes whenever rows of On Now may have come or gone.
    struct OnNowRows: Equatable { let openings: Int, start: Int, revision: String, matches: String }
    var onNowRows: OnNowRows {
        OnNowRows(openings: onNowOpenings, start: onNow?.startOffset ?? 0, revision: onNow?.lineupRevision ?? "",
                  matches: onNow?.searchRevision ?? "")
    }
}
