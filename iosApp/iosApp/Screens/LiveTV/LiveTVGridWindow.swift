import SwiftUI

/// Keep the selection across scrolling, but resolve its content from the latest guide.
struct LiveTVGuideSelection {
    let channelId: String
    let blockId: String

    init(_ block: LiveTVGuideBlock) {
        channelId = block.channelId
        blockId = block.id
    }

    func resolve(in guide: LiveTVGuideWindow) -> (row: LiveTVGuideChannelRow, block: LiveTVGuideBlock)? {
        guard let row = guide.row(for: channelId),
              let block = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
                .first(where: { $0.id == blockId }) else { return nil }
        return (row, block)
    }
}

/// The part of the guide's time a grid has on screen, in half hours. A grid
/// builds only the programs inside it, so a row costs what the screen shows
/// of it and not what the whole window holds.
struct LiveTVGridWindow: Equatable, Sendable {
    /// The half hour at the leading edge, counted from the guide's start.
    var firstStep: Int
    /// How many half hours the screen spans, rounded up.
    var stepCount: Int

    /// One half hour is built past each edge, so a program is there before
    /// it scrolls in and focus always has a neighbour to move to.
    static let margin = 1

    /// The window a grid scrolled to `offset` shows in a viewport `viewport`
    /// wide. Scrolling inside one half hour answers the same window, so a
    /// grid that reads it is not rebuilt for every point it moves.
    static func visible(offset: Double, viewport: Double, stepWidth: Double) -> LiveTVGridWindow {
        guard stepWidth > 0, viewport > 0 else { return LiveTVGridWindow(firstStep: 0, stepCount: 0) }
        let first = Int((max(0, offset) / stepWidth).rounded(.down))
        let last = Int(((max(0, offset) + viewport) / stepWidth).rounded(.up))
        return LiveTVGridWindow(firstStep: first, stepCount: max(1, last - first))
    }

    /// The blocks of one row to build, and how far the first of them starts
    /// after the guide does. `blocks` is in time order and tiles the row.
    func slice(
        of blocks: [LiveTVGuideBlock], guideStart: Date, step: TimeInterval = LiveTVGuideLoader.step
    ) -> (leading: TimeInterval, blocks: ArraySlice<LiveTVGuideBlock>) {
        guard stepCount > 0, !blocks.isEmpty else { return (0, blocks[...]) }
        let from = guideStart.addingTimeInterval(Double(firstStep - Self.margin) * step)
        let to = guideStart.addingTimeInterval(Double(firstStep + stepCount + Self.margin) * step)
        guard let lower = blocks.firstIndex(where: { $0.end > from }) else {
            return (blocks[blocks.count - 1].end.timeIntervalSince(guideStart), blocks[blocks.endIndex...])
        }
        var upper = lower
        while upper < blocks.count, blocks[upper].start < to { upper += 1 }
        return (max(0, blocks[lower].start.timeIntervalSince(guideStart)), blocks[lower..<upper])
    }
}

/// Where a guide grid is scrolled to. The offset changes on every frame of a
/// scroll. Only the pinned column, clock, and labels track that exact offset.
/// The rows still slice their programs once per half hour.
/// A view that reads `window` or `hiddenTicks` instead is not drawn again on
/// every frame.
@MainActor
@Observable
final class LiveTVGridScroll {
    var x: Double = 0
    private var visibleWidth: Double = 0
    @ObservationIgnored private var stepWidth: Double = 0
    var window = LiveTVGridWindow(firstStep: 0, stepCount: 0)
    /// How many ticks of the ruler, from the first, have their label cut by
    /// the leading edge.
    private(set) var hiddenTicks = 0
    /// Where a tick's label starts after its line.
    static let tickInset: Double = 10
    /// Read by the keyboard and focus moves, never by a view's body.
    @ObservationIgnored var y: Double = 0
    @ObservationIgnored var viewport: CGSize = .zero

    func update(x: Double, viewportWidth: Double, stepWidth: Double) {
        let clamped = max(0, x)
        self.stepWidth = stepWidth
        if clamped != self.x { self.x = clamped }
        if viewportWidth != visibleWidth { visibleWidth = viewportWidth }
        let next = LiveTVGridWindow.visible(offset: clamped, viewport: viewportWidth, stepWidth: stepWidth)
        if next != window { window = next }
        let hidden = stepWidth > 0 ? max(0, Int(((clamped - Self.tickInset) / stepWidth).rounded(.up))) : 0
        if hidden != hiddenTicks { hiddenTicks = hidden }
    }

    /// Portion of a cell available for its label, measured from its leading edge.
    /// A restored scroll position need not lie on a half-hour boundary.
    ///
    /// Only a cell that an edge can pass through before `window` changes reads
    /// the exact offset, and is drawn again with every frame of a scroll.
    func visibleContent(start: Double, width: Double) -> Range<Double> {
        guard visibleWidth > 0 else { return 0..<width }
        if stepWidth > 0 {
            let first = Double(window.firstStep) * stepWidth, last = first + Double(window.stepCount) * stepWidth
            if start >= first + stepWidth, start + width <= last - stepWidth { return 0..<width }
            if start + width <= first { return width..<width }
            if start >= last { return 0..<0 }
        }
        let lower = min(width, max(0, x - start))
        let upper = min(width, max(lower, x + visibleWidth - start))
        return lower..<upper
    }
}

/// Moves with the grid's place in time: against it for the ruler, which
/// scrolls along, and with it for what stays at the leading edge. Only the
/// offset is worked out on a frame of a scroll, not what it moves.
struct LiveTVFollowsTime: ViewModifier {
    let scroll: LiveTVGridScroll
    var isPinned = false

    func body(content: Content) -> some View { content.offset(x: isPinned ? scroll.x : -scroll.x) }
}

extension LiveTVGuideWindow {
    /// The block each channel shows at `now`, by channel id, for the blocks a
    /// grid draws. It changes only when a program boundary passes, so a grid
    /// that keeps it redraws its "on now" marks then and not on every tick.
    func onNowBlockIds(at now: Date) -> [String: String] {
        guard now >= start, now < end else { return [:] }
        var result: [String: String] = [:]
        for row in rows {
            guard var index = row.blockIndex(at: now), row.blocks[index].start <= now,
                  row.blocks[index].end > now else { continue }
            // A group uses the first clip's id. Locate that clip without
            // rebuilding every row of the grid on each clock tick.
            if row.blocks[index].isShorter(than: LiveTVGuideBlock.shortProgram) {
                while index > 0, row.blocks[index - 1].isShorter(than: LiveTVGuideBlock.shortProgram) {
                    index -= 1
                }
            }
            result[row.id] = row.blocks[index].id
        }
        return result
    }
}
