#if !os(tvOS)
import SwiftUI

/// Sizes of the guide grid. The phone's grid is the same grid, smaller.
struct LiveTVGridMetrics: Equatable {
    var channelColumnWidth: CGFloat
    var rowHeight: CGFloat
    var pointsPerMinute: CGFloat
    var rulerHeight: CGFloat = 32

    static let regular = LiveTVGridMetrics(channelColumnWidth: 204, rowHeight: 68, pointsPerMinute: 6)
    static func compact(width: CGFloat) -> Self {
        // Two half hours fit beside the pinned column on a portrait phone.
        let column: CGFloat = 106
        return Self(channelColumnWidth: column, rowHeight: 66,
                    pointsPerMinute: min(6, max(4.2, (width - column) / 60)), rulerHeight: 44)
    }

    var isCompact: Bool { channelColumnWidth < 160 }

    /// Wider ticks at accessibility sizes leave room for both ends of a time range.
    func adjusted(for type: DynamicTypeSize) -> Self {
        guard type.isAccessibilitySize else { return self }
        var larger = self
        if isCompact { larger.channelColumnWidth = 132 }
        larger.pointsPerMinute = max(pointsPerMinute, 8)
        larger.rulerHeight = max(rulerHeight, 48)
        return larger
    }

    /// The channel's tile in the pinned column.
    var tileSize: CGFloat { channelColumnWidth >= 160 ? 38 : 30 }

    func width(of interval: TimeInterval) -> CGFloat {
        max(0, CGFloat(interval / 60) * pointsPerMinute)
    }
}

private struct LiveTVTimeSnapping: ScrollTargetBehavior {
    let interval: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard interval > 0, context.axes.contains(.horizontal) else { return }
        let snapped = (target.rect.minX / interval).rounded() * interval
        target.rect.origin.x = min(max(0, context.contentSize.width - context.containerSize.width), max(0, snapped))
    }
}

/// The guide as a grid of channels by time. The channel column and the time
/// ruler stay in place while the programs scroll both ways.
///
/// Only what is on screen is built: rows come from a lazy stack, and each row
/// builds the programs inside the time the screen shows (``LiveTVGridWindow``).
/// A lineup of several hundred channels costs what a screenful costs.
///
/// The grid is one keyboard focus target: the arrow keys move a highlight
/// through the programs by time, Return watches the channel and Space shows
/// the program's details. Every block is also a button for touch, the
/// pointer and VoiceOver.
struct LiveTVGuideGrid: View {
    let guide: LiveTVGuideWindow
    let store: LiveTVStore
    let metrics: LiveTVGridMetrics
    /// The block the panel above the grid shows.
    var selected: String? = nil
    var onRestore: ((LiveTVGuideBlock) -> Void)?
    var onDetails: ((LiveTVChannel, LiveTVGuideBlock) -> Void)?
    let onSelect: (LiveTVGuideBlock) -> Void
    let onWatch: (LiveTVChannel) -> Void
    let onToggleFavorite: (LiveTVChannel) -> Void

    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction
    @State private var scroll = LiveTVGridScroll()
    @State private var rowInset: CGFloat = 0
    @Namespace private var rowViewport
    @State private var horizontal = ScrollPosition(edge: .leading)
    @State private var vertical = ScrollPosition(edge: .top)
    /// The block each channel shows now, by channel.
    @State private var onNow: [String: String] = [:]
    /// Kept, since a body that runs again would start it over.
    @State private var clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    /// The block the keyboard highlight is on.
    @State private var highlighted: String?
    @FocusState private var gridFocused: Bool

    private var format: LiveTVFormat { store.format(locale: locale) }

    @ScaledMetric(relativeTo: .subheadline) private var scaledRowHeight: CGFloat = 66
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var extraTimeLine: CGFloat = 16
    #endif
    private var rowHeight: CGFloat {
        #if os(iOS)
        // A wrapped title and a wrapped time range each need two lines.
        if typeSize.isAccessibilitySize { return scaledRowHeight + extraTimeLine }
        #endif
        return max(metrics.rowHeight, scaledRowHeight)
    }

    private var contentWidth: CGFloat { metrics.width(of: guide.end.timeIntervalSince(guide.start)) }

    /// A row's blocks as the grid draws them, short programs grouped.
    private func drawnBlocks(_ row: LiveTVGuideChannelRow) -> [LiveTVGuideBlock] {
        row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
    }

    var body: some View {
        let trackWidth = metrics.channelColumnWidth + contentWidth
        let rtl = direction == .rightToLeft
        let viewportID = rowViewport
        VStack(spacing: 0) {
            LiveTVGridRuler(guide: guide, store: store, format: format, metrics: metrics, scroll: scroll)
                .padding(.leading, metrics.channelColumnWidth + rowInset)
                .accessibilityHidden(true)
                .overlay(alignment: .leading) {
                    if store.usesLiveGuide {
                        let aligned = showsNow
                        HStack(spacing: 0) {
                            if !aligned {
                                Button { store.showNow() } label: {
                                    Text(.tvGuideNow).font(.subheadline.bold())
                                        .lineLimit(1).minimumScaleFactor(0.5)
                                        .frame(width: metrics.channelColumnWidth - 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                            }
                            Menu {
                                Button(.tvGuideNow) { store.showNow() }
                                Button(.tvGuideEarlier) { store.shiftWindow(by: -LiveTVGuideLoader.shift) }
                                    .disabled(!store.canShiftEarlier)
                                Button(.tvGuideLater) { store.shiftWindow(by: LiveTVGuideLoader.shift) }
                                    .disabled(!store.canShiftLater)
                            } label: {
                                HStack(spacing: 4) {
                                    if aligned { Text(.tvGuideNow).lineLimit(1).minimumScaleFactor(0.5) }
                                    Image(systemName: aligned ? "chevron.down" : "clock").font(aligned ? .caption2 : .body)
                                }
                                .font(.subheadline.bold())
                                .frame(width: aligned ? metrics.channelColumnWidth : 44, height: 44)
                                .contentShape(Rectangle())
                            }
                            .accessibilityLabel(Text(.tvGuideGuide))
                        }
                        .frame(width: metrics.channelColumnWidth)
                    }
                }

            // The time axis scrolls outside and the channels inside it, so
            // the rows are a lazy stack of the vertical scroll and each axis
            // keeps the system's own scrolling.
            ScrollView(.horizontal) {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(guide.rows) { row in
                            LiveTVGridRow(
                                row: row, guideStart: guide.start, metrics: metrics, rowHeight: rowHeight,
                                contentWidth: contentWidth, rowInset: rowInset, format: format, scroll: scroll,
                                onNowId: onNow[row.id], highlighted: gridFocused ? highlighted : nil,
                                selected: selected, colorBy: store.guideColor, onDetails: onDetails,
                                onSelect: { block in
                                    highlighted = block.id
                                    onSelect(block)
                                },
                                onWatch: onWatch, onToggleFavorite: onToggleFavorite
                            )
                            .onAppear {
                                if guide.hasMoreChannels, guide.rows.suffix(6).contains(where: { $0.id == row.id }) {
                                    store.loadMore(.fullGuide)
                                }
                            }
                        }
                        #if os(iOS)
                        if guide.hasMoreChannels {
                            LiveTVPageEnd(store: store, view: .fullGuide, count: guide.rows.count)
                                .frame(width: max(150, scroll.viewport.width))
                                .modifier(LiveTVFollowsTime(scroll: scroll, isPinned: true))
                        }
                        #endif
                    }
                    .overlay(alignment: .topLeading) { nowLine }
                    // A Mac with permanent scrollbars can reserve space at
                    // the leading edge of an RTL list. Match the actual rail.
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        let bounds = proxy.frame(in: .named(viewportID))
                        return max(0, rtl ? trackWidth - bounds.maxX : bounds.minX)
                    } action: { rowInset = $0 }
                }
                .scrollIndicators(.hidden)
                .scrollPosition($vertical)
                .onScrollGeometryChange(for: [Double].self) {
                    [$0.contentOffset.y, $0.containerSize.height]
                } action: { _, geometry in
                    scroll.y = geometry[0]
                    scroll.viewport.height = geometry[1]
                    if !geometry[1].isZero { restoreChannel() }
                    if guide.startOffset > 0, store.returnChannelID == nil, geometry[0] < 3 * rowHeight {
                        store.loadMore(.fullGuide, earlier: true)
                    }
                }
                .frame(width: trackWidth)
                .coordinateSpace(name: viewportID)
            }
            .scrollPosition($horizontal)
            .scrollTargetBehavior(LiveTVTimeSnapping(interval: store.usesLiveGuide ? metrics.width(of: LiveTVGuideLoader.step) : 0))
            .onScrollGeometryChange(for: [Double].self) { geometry in
                // Only a sidebar on the physical left shifts contentOffset.x.
                // The container already measures the width beside the sidebar.
                let leftInset = rtl ? geometry.contentInsets.trailing : geometry.contentInsets.leading
                return [geometry.contentOffset.x + leftInset, geometry.containerSize.width]
            } action: { _, geometry in
                scroll.viewport.width = geometry[1]
                scroll.update(
                    x: geometry[0],
                    viewportWidth: max(0, geometry[1] - metrics.channelColumnWidth - rowInset),
                    stepWidth: metrics.width(of: LiveTVGuideLoader.step)
                )
                // The clock moves the window only for a viewer who is at now.
                if store.usesLiveGuide, store.followsNow { store.holdsGuideWindow = !showsNow }
            }
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                move(press.key)
                return .handled
            }
            .onKeyPress(.return) {
                guard let found = highlightedBlock else { return .ignored }
                onWatch(found.row.channel)
                return .handled
            }
            .onKeyPress(.space) {
                guard let found = highlightedBlock else { return .ignored }
                if let onDetails { onDetails(found.row.channel, found.block) } else { onSelect(found.block) }
                return .handled
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.tvGuideGridLabel))
        .onChange(of: guide, initial: true) { before, now in
            holdRows(before, now)
            refreshOnNow()
            restoreChannel()
        }
        .onChange(of: store.fullGuideRequests) { _, _ in restoreChannel() }
        // Now, Earlier and Later show the start of their window, wherever
        // the grid had been scrolled to in time.
        .onChange(of: store.nowRequests) { _, _ in scrollToStart() }
        .onChange(of: guide.start) { _, _ in scrollToStart() }
        .onChange(of: metrics) { _, _ in scrollToStart() }
        .onAppear { scrollToStart() }
        .onReceive(clock) { _ in refreshOnNow() }
    }

    /// The half hour at the leading edge is the one that is on.
    private var showsNow: Bool {
        let showing = guide.start.addingTimeInterval(Double(scroll.window.firstStep) * LiveTVGuideLoader.step)
        let now = store.serverNow
        return showing <= now && showing.addingTimeInterval(LiveTVGuideLoader.step) > now
    }

    private var nowLine: some View {
        LiveTVNow(store: store) { now in
            let x = metrics.width(of: now.timeIntervalSince(guide.start))
            if now >= guide.start, now < guide.end, x >= scroll.x {
                Rectangle()
                    .fill(Color.red.opacity(0.78))
                    .blendMode(.lighten)
                    .frame(width: 2, height: CGFloat(guide.rows.count) * rowHeight)
                    .offset(x: metrics.channelColumnWidth + x)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Rows went in or out above: stay on the channel the viewer was at.
    private func holdRows(_ before: LiveTVGuideWindow, _ now: LiveTVGuideWindow) {
        let top = Int(scroll.y / rowHeight)
        // At the very top a new first channel shows, unless it is an earlier page.
        guard scroll.y > 0 || now.startOffset < before.startOffset, before.rows.indices.contains(top) else { return }
        let places = Dictionary(now.rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in top..<before.rows.count {
            guard let place = places[before.rows[index].id] else { continue }
            if place != index { vertical.scrollTo(y: max(0, scroll.y + CGFloat(place - index) * rowHeight)) }
            return
        }
    }

    /// A request from the player can arrive before the guide or its viewport.
    private func restoreChannel() {
        guard scroll.viewport.height > 0, let id = store.returnChannelID,
              let index = guide.rows.firstIndex(where: { $0.id == id }) else { return }
        let center = (CGFloat(index) + 0.5) * rowHeight
        vertical.scrollTo(y: max(0, center - scroll.viewport.height / 2))
        if let block = Self.block(at: store.serverNow, in: drawnBlocks(guide.rows[index])) {
            highlighted = block.id
            onRestore?(block)
        }
        store.takeGuideReturnChannelID()
    }

    /// Explicit Earlier and Later choices start at the requested time, even
    /// when part of that window still contains the current program.
    private func scrollToStart() {
        let now = store.serverNow
        guard store.followsNow, now >= guide.start, now < guide.end else {
            horizontal.scrollTo(edge: .leading)
            return
        }
        // A wide guide has room for context before the current half hour.
        // Keep that context on reopen and after a resize, too.
        let elapsed = now.timeIntervalSince(guide.start)
        let step = LiveTVGuideLoader.step
        let preceding = metrics.isCompact || store.usesLiveGuide ? 0 : step
        let offset = max(0, (elapsed / step).rounded(.down) * step - preceding)
        horizontal.scrollTo(x: metrics.width(of: offset))
    }

    /// The "on now" marks change when a program boundary passes, not on
    /// every tick of the clock.
    private func refreshOnNow() {
        let next = guide.onNowBlockIds(at: store.serverNow)
        if next != onNow { onNow = next }
    }

    // MARK: Keyboard

    private var highlightedBlock: (row: LiveTVGuideChannelRow, block: LiveTVGuideBlock)? {
        guard let highlighted else { return nil }
        for row in guide.rows {
            if let block = drawnBlocks(row).first(where: { $0.id == highlighted }) { return (row, block) }
        }
        return nil
    }

    /// Moves the highlight one block along a row, or to the block at the same
    /// time on the row above or below.
    private func move(_ key: KeyEquivalent) {
        let now = store.serverNow
        guard let current = highlightedBlock,
              let rowIndex = guide.rows.firstIndex(where: { $0.id == current.row.id }) else {
            // Nothing highlighted yet: start on what the first channel shows now.
            if let first = guide.rows.first, let block = Self.block(at: now, in: drawnBlocks(first)) {
                highlight(block, rowIndex: 0)
            }
            return
        }
        let blocks = drawnBlocks(current.row)
        guard let blockIndex = blocks.firstIndex(where: { $0.id == current.block.id }) else { return }
        switch key {
        case .leftArrow, .rightArrow:
            let earlier = (key == .leftArrow) == (direction == .leftToRight)
            let next = blockIndex + (earlier ? -1 : 1)
            if blocks.indices.contains(next) { highlight(blocks[next], rowIndex: rowIndex) }
        case .upArrow, .downArrow:
            let target = rowIndex + (key == .upArrow ? -1 : 1)
            guard guide.rows.indices.contains(target) else { return }
            // Stay at the time the highlight is on, or now when it spans it.
            let anchor = current.block.start <= now && current.block.end > now
                ? now : max(current.block.start, guide.start)
            if let block = Self.block(at: anchor, in: drawnBlocks(guide.rows[target])) {
                highlight(block, rowIndex: target)
            }
        default:
            break
        }
    }

    /// The block that holds `date`, or the last one before it.
    private static func block(at date: Date, in blocks: [LiveTVGuideBlock]) -> LiveTVGuideBlock? {
        blocks.first { $0.end > date } ?? blocks.last
    }

    /// Highlights `block` and scrolls each axis only as far as it takes to
    /// show it. The offsets are computed, since a block outside the built
    /// window has no view to scroll to.
    private func highlight(_ block: LiveTVGuideBlock, rowIndex: Int) {
        highlighted = block.id
        let left = metrics.width(of: block.start.timeIntervalSince(guide.start))
        let right = metrics.width(of: block.end.timeIntervalSince(guide.start))
        let visibleWidth = max(0, scroll.viewport.width - metrics.channelColumnWidth - rowInset)
        let top = CGFloat(rowIndex) * rowHeight
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            if left < scroll.x {
                horizontal.scrollTo(x: left)
            } else if right > scroll.x + visibleWidth {
                horizontal.scrollTo(x: min(left, max(0, right - visibleWidth)))
            }
            if top < scroll.y {
                vertical.scrollTo(y: top)
            } else if top + rowHeight > scroll.y + scroll.viewport.height {
                vertical.scrollTo(y: top + rowHeight - scroll.viewport.height)
            }
        }
    }
}

/// The ruler is as wide as the whole window of time. It is drawn over a strip
/// of the grid's own width, so it cannot widen the page, and follows the
/// grid's horizontal offset.
private struct LiveTVGridRuler: View {
    let guide: LiveTVGuideWindow
    let store: LiveTVStore
    let format: LiveTVFormat
    let metrics: LiveTVGridMetrics
    let scroll: LiveTVGridScroll

    var body: some View {
        Color.clear
            .frame(height: metrics.rulerHeight)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                ticks
                    .fixedSize()
                    .overlay(alignment: .bottomLeading) {
                        LiveTVNow(store: store) { now in
                            if now >= guide.start, now < guide.end {
                                Capsule().fill(.red)
                                    .frame(width: 16, height: 4)
                                    .offset(x: metrics.width(of: now.timeIntervalSince(guide.start)) - 8)
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    .modifier(LiveTVFollowsTime(scroll: scroll))
            }
            .clipped()
    }

    private var ticks: some View {
        let step = LiveTVGuideLoader.step
        let count = Int((guide.end.timeIntervalSince(guide.start) / step).rounded(.up))
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let tick = guide.start.addingTimeInterval(Double(index) * step)
                Tick(label: format.rulerLabel(tick, in: guide), time: format.rulerTime(tick, in: guide),
                     index: index, metrics: metrics, scroll: scroll)
            }
        }
    }

    private struct Tick: View {
        let label: String
        let time: String
        let index: Int
        let metrics: LiveTVGridMetrics
        let scroll: LiveTVGridScroll

        var body: some View {
            let width = metrics.width(of: LiveTVGuideLoader.step)
            let visible = scroll.visibleContent(start: CGFloat(index) * width, width: width)
            ViewThatFits(in: .horizontal) {
                Text(verbatim: label)
                    .padding(.leading, 6)
                Text(verbatim: time)
                    .padding(.leading, 6)
                // A partial clock at the viewport edge can read as a different time.
                Color.clear.frame(width: 0)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.siloSecondaryText)
            .lineLimit(1)
            .frame(width: visible.upperBound, height: metrics.rulerHeight, alignment: .leading)
            .opacity(visible.lowerBound == 0 ? 1 : 0)
            .frame(width: width, alignment: .leading)
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.14)).frame(width: 1)
            }
        }
    }
}

/// One channel of the grid: its name, pinned at the leading edge, and the
/// programs inside the time the screen shows.
private struct LiveTVGridRow: View {
    let row: LiveTVGuideChannelRow
    let guideStart: Date
    let metrics: LiveTVGridMetrics
    let rowHeight: CGFloat
    let contentWidth: CGFloat
    let rowInset: CGFloat
    let format: LiveTVFormat
    let scroll: LiveTVGridScroll
    /// The block this channel shows now.
    let onNowId: String?
    let highlighted: String?
    let selected: String?
    let colorBy: LiveTVGuideColor
    let onDetails: ((LiveTVChannel, LiveTVGuideBlock) -> Void)?
    let onSelect: (LiveTVGuideBlock) -> Void
    let onWatch: (LiveTVChannel) -> Void
    let onToggleFavorite: (LiveTVChannel) -> Void

    var body: some View {
        let built = scroll.window.slice(
            of: row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram), guideStart: guideStart
        )
        HStack(spacing: 0) {
            LiveTVGridChannelCell(
                channel: row.channel, metrics: metrics, rowHeight: rowHeight, rowInset: rowInset, scroll: scroll,
                onWatch: onWatch, onToggleFavorite: onToggleFavorite
            )
            .zIndex(1)
            HStack(spacing: 0) {
                Color.clear.frame(width: metrics.width(of: built.leading), height: 1)
                ForEach(built.blocks) { block in
                    cell(block)
                }
            }
            .frame(width: contentWidth, height: rowHeight, alignment: .leading)
        }
        .frame(height: rowHeight, alignment: .leading)
        .overlay(alignment: .bottom) { Divider().opacity(0.4) }
    }

    private func cell(_ block: LiveTVGuideBlock) -> some View {
        let width = metrics.width(of: block.end.timeIntervalSince(block.start))
        let isNow = block.id == onNowId
        let start = metrics.width(of: block.start.timeIntervalSince(guideStart))
        return Button {
            onSelect(block)
        } label: {
            LiveTVGridCellLabel(
                block: block, format: format, scroll: scroll, start: start, totalWidth: width,
                isNow: isNow, isHighlighted: highlighted == block.id, isSelected: selected == block.id,
                tint: colorBy.tint(of: block, on: row.channel)?.accent, showsMark: !metrics.isCompact,
                accent: row.channel.isLive ? row.channel.liveTint : row.channel.accentColor
            )
            .frame(width: max(0, width - 2), height: rowHeight - 6, alignment: .leading)
            .padding(.horizontal, 1)
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
        .frame(width: width, height: rowHeight)
        .contextMenu {
            if let onDetails {
                Button { onDetails(row.channel, block) } label: {
                    Label(AppLanguage.string(.tvMenuDetails, locale: format.locale), systemImage: "info.circle")
                }
            }
            LiveTVGridFavoriteButton(channel: row.channel, onToggle: onToggleFavorite)
        }
        .accessibilityLabel(Text(verbatim: format.accessibilityLabel(for: block, channel: row.channel, isOnNow: isNow)))
        .accessibilityAction(named: Text(.tvChannelWatch(row.channel.displayName))) { onWatch(row.channel) }
    }
}

/// The favorite action in the long-press menus of a channel and its programs.
private struct LiveTVGridFavoriteButton: View {
    let channel: LiveTVChannel
    let onToggle: (LiveTVChannel) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Button {
            onToggle(channel)
        } label: {
            Label(
                AppLanguage.string(channel.favorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite, locale: locale),
                systemImage: channel.favorite ? "star.slash" : "star"
            )
        }
    }
}

/// A channel's name at the start of its row. It moves with the rows up and
/// down and stays at the leading edge while the programs scroll under it.
private struct LiveTVGridChannelCell: View {
    let channel: LiveTVChannel
    let metrics: LiveTVGridMetrics
    let rowHeight: CGFloat
    let rowInset: CGFloat
    let scroll: LiveTVGridScroll
    let onWatch: (LiveTVChannel) -> Void
    let onToggleFavorite: (LiveTVChannel) -> Void

    var body: some View {
        Button {
            onWatch(channel)
        } label: {
            HStack(spacing: 8) {
                if metrics.isCompact {
                    VStack(spacing: 3) {
                        HStack(spacing: 6) {
                            LiveTVChannelTile(channel: channel, size: metrics.tileSize)
                            if let number = channel.number {
                                Text(verbatim: number).font(.subheadline.bold()).monospacedDigit()
                                    .lineLimit(1).minimumScaleFactor(0.75)
                            }
                            if channel.favorite { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow) }
                        }
                        Text(verbatim: channel.name)
                            .font(.caption2.weight(.semibold)).foregroundStyle(Color.siloOnSurface)
                            .multilineTextAlignment(.center)
                            .lineLimit(channel.isUnplayable ? 1 : 2).minimumScaleFactor(0.8)
                            // Larger, a single long word no longer fits the column.
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        unplayableMark
                    }.frame(maxWidth: .infinity)
                } else {
                    LiveTVChannelTile(channel: channel, size: metrics.tileSize)
                    VStack(alignment: .leading, spacing: 2) {
                        LiveTVChannelLabel(channel: channel)
                        unplayableMark
                    }
                    Spacer(minLength: 0)
                }
                if channel.favorite && !metrics.isCompact {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.yellow)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .opacity(channel.isUnplayable ? 0.5 : 1)
            .frame(width: metrics.channelColumnWidth, height: rowHeight, alignment: .leading)
            // Extend the pinned background across the leading scrollbar gutter
            // without changing the program column's origin.
            .padding(.leading, rowInset)
            .background(Color.siloPageCanvas)
            .overlay(alignment: .trailing) { Divider().opacity(0.6) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            LiveTVGridFavoriteButton(channel: channel, onToggle: onToggleFavorite)
        }
        .accessibilityLabel(Text(.tvChannelWatch(channel.displayName)))
        .accessibilityValue(channel.isUnplayable ? Text(.tvLiveUnplayable) : Text(verbatim: ""))
        .padding(.leading, -rowInset)
        .modifier(LiveTVFollowsTime(scroll: scroll, isPinned: true))
    }

    @ViewBuilder private var unplayableMark: some View {
        if channel.isUnplayable {
            Text(.tvLiveUnplayable).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

/// Give the program title priority over metadata. A gap has its own label.
private struct LiveTVGridCellLabel: View {
    let block: LiveTVGuideBlock
    let format: LiveTVFormat
    let scroll: LiveTVGridScroll
    let start: CGFloat
    let totalWidth: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize
    let isNow: Bool
    let isHighlighted: Bool
    let isSelected: Bool
    /// The color of the program's kind or of its channel, as the viewer chose.
    let tint: Color?
    /// A phone's cells are too narrow for New and Live beside a title. The
    /// details, the player and VoiceOver say them.
    let showsMark: Bool
    /// The channel's color, for the edge of what is on now.
    let accent: Color

    var body: some View {
        let visible = scroll.visibleContent(start: start, width: totalWidth)
        let width = max(0, visible.upperBound - visible.lowerBound - 2)
        let hiddenWidth = visible.lowerBound
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(fill)
            if isNow || tint != nil, block.hasListing, width >= 10 {
                Capsule().fill((tint ?? accent).opacity(isNow ? 0.9 : 0.6)).frame(width: 3, height: 28)
                    .padding(.leading, hiddenWidth + 4)
            }
            if isHighlighted || isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white, lineWidth: 2)
            }
            if width >= 52, let title = block.gridTitle(locale: format.locale) {
                let narrow = width < (typeSize.isAccessibilitySize ? 180 : 124)
                let range = block.shownRange
                let clockChanges = format.zone.secondsFromGMT(for: range.start) != format.zone.secondsFromGMT(for: range.end)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font((narrow ? Font.caption : .subheadline).weight(.semibold))
                        .marked(showsMark ? block.detailProgram?.mark(onNow: isNow) : nil, orElse: .nowhere)
                        .foregroundStyle(block.isUnlisted ? Color.siloSecondaryText : .siloOnSurface)
                        .multilineTextAlignment(.leading)
                        .lineLimit(typeSize.isAccessibilitySize && narrow ? 3 : 2)
                        .minimumScaleFactor(0.8)
                        .layoutPriority(1)
                    if block.isUnlisted {
                        EmptyView()
                    } else if !clockChanges, !narrow, block.shortProgramCount == 0, let program = block.program, let line = format.episodeLine(program) {
                        Text(verbatim: line)
                            .font(.caption)
                            .foregroundStyle(secondLine)
                            .lineLimit(1)
                    } else if !narrow {
                        Text(verbatim: format.timeRange(range.start, range.end))
                            .font(.caption)
                            .foregroundStyle(secondLine)
                            .lineLimit(typeSize.isAccessibilitySize || clockChanges ? 2 : 1)
                            .monospacedDigit()
                            .minimumScaleFactor(0.82)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.leading, isNow || tint != nil ? 4 : 0)
                .frame(width: width, alignment: .leading)
                .padding(.leading, hiddenWidth)
            } else if width >= 52 {
                Text(.tvGuideNothingScheduled)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.siloSecondaryText)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 8)
                    .frame(width: width, alignment: .leading)
                    .padding(.leading, hiddenWidth)
            } else if width >= 18 {
                Image(systemName: block.gridTitle(locale: format.locale) == nil ? "clock" : "ellipsis")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.siloSecondaryText)
                    .frame(width: width)
                    .padding(.leading, hiddenWidth)
            }
        }
        .clipped()
    }

    /// The muted ink is too faint on a strong tint.
    private var secondLine: Color {
        isNow && tint != nil ? Color.siloOnSurface.opacity(0.85) : Color.siloSecondaryText
    }

    private var fill: Color {
        if !block.hasListing { return Color.secondary.opacity(0.06) }
        if let tint { return tint.opacity(isNow ? 0.32 : 0.15) }
        return isNow ? Color.siloOnSurface.opacity(0.13) : Color.secondary.opacity(0.12)
    }
}
#endif
