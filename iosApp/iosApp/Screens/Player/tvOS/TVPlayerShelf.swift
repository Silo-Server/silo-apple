#if os(tvOS)
import SwiftUI

/// The rows under the player's buttons, in the order they stand.
enum TVPlayerShelfRow: Hashable {
    case chapters, upNext, recentChannels, neighbours, info
}

/// A card of a row, for the way back to it.
struct TVPlayerShelfPlace: Equatable {
    let row: TVPlayerShelfRow
    var item: String?
}

/// Hears focus move for a view that only wants to act on it. A view whose own
/// body reads a focus value is built again, with all it holds, on every move.
struct TVFocusReader<Value: Hashable>: View {
    let focus: FocusState<Value?>.Binding
    let onChange: (Value?, Value?) -> Void

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: focus.wrappedValue) { onChange($0, $1) }
    }
}

/// The card each row was left from. Kept on every move, which draws nothing.
@MainActor
final class TVPlayerShelfPlaces {
    private var places: [TVPlayerShelfRow: TVPlayerCollectionPlace] = [:]

    func place(in row: TVPlayerShelfRow) -> TVPlayerCollectionPlace {
        if let place = places[row] { return place }
        let place = TVPlayerCollectionPlace()
        places[row] = place
        return place
    }

    subscript(row: TVPlayerShelfRow) -> TVPlayerShelfPlace { .init(row: row, item: place(in: row).item) }
}

/// Rows one above the other, one at a time in view. Focus is native. SwiftUI
/// knows which row has it, and the row itself which card.
struct TVPlayerShelf<Row: View>: View {
    let rows: [TVPlayerShelfRow]
    let focus: FocusState<TVPlayerShelfRow?>.Binding
    let title: (TVPlayerShelfRow) -> Text
    /// A panel over the rows has focus, and they wait as they are.
    var isHeld = false
    /// The row the controls open on, which has to be there for it.
    var opensOn: TVPlayerShelfRow?
    let onBack: () -> Void
    @ViewBuilder let row: (TVPlayerShelfRow) -> Row
    /// The row with focus.
    @State private var current: TVPlayerShelfRow?
    @State private var isReady = false

    /// Rows that were near once. They stay, and keep their place, until the
    /// controls close.
    @State private var built: Set<TVPlayerShelfRow> = []

    /// The first row comes right after the controls themselves, so that they
    /// open at once. The second follows once they stand, and from then on each
    /// row before focus can reach it.
    private func isBuilt(_ row: TVPlayerShelfRow) -> Bool {
        guard let index = rows.firstIndex(of: row) else { return false }
        if index == 0 && (isReady || opensOn != nil) || built.contains(row) { return true }
        return (current ?? opensOn).flatMap(rows.firstIndex).map { abs($0 - index) <= 1 } ?? false
    }

    private func keepNear(_ current: TVPlayerShelfRow) {
        guard let index = rows.firstIndex(of: current) else { return }
        let near = Set(rows[max(0, index - 1)...min(rows.count - 1, index + 1)])
        if !near.isSubset(of: built) { built.formUnion(near) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows, id: \.self) { id in
                        VStack(alignment: .leading, spacing: 8) {
                            title(id)
                                .font(.system(size: 30, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                                .padding(.horizontal, TVPlayerMetrics.margin)
                                .accessibilityAddTraits(.isHeader)
                            if isBuilt(id) {
                                row(id)
                                    .focusSection()
                                    .defaultFocus(focus, id, priority: .userInitiated)
                                    // Focus comes back from a panel to its own row.
                                    .disabled(isHeld && id != current)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: TVPlayerMetrics.rowHeight, alignment: .top)
                        .padding(.bottom, id == rows.last ? TVPlayerMetrics.shelfOpen - TVPlayerMetrics.rowHeight : 0)
                        .id(id)
                    }
                }
                .scrollTargetLayout()
            }
            // Focus moves the scroll view too. It always comes to rest on a whole row.
            .scrollTargetBehavior(.viewAligned)
            .background { TVFocusReader(focus: focus) { _, now in
                // Behind a panel it stays the row that opened it.
                guard now != nil || !isHeld else { return }
                current = now
                guard let target = now ?? rows.first else { return }
                keepNear(target)
                withAnimation(.easeOut(duration: 0.24)) { proxy.scrollTo(target, anchor: .top) }
            } }
            // A row that comes in above, once it is read, moves the one with focus.
            .onChange(of: rows) { _, _ in
                if let current { proxy.scrollTo(current, anchor: .top) }
            }
        }
        .onExitCommand(perform: onBack)
        .task {
            try? await Task.sleep(for: .milliseconds(60))
            if Task.isCancelled { return }
            isReady = true
            try? await Task.sleep(for: .milliseconds(290))
            if !Task.isCancelled, let first = rows.first { keepNear(first) }
        }
    }
}

/// Recent Channels and the channels around the one playing. Everything it shows
/// it reads itself, so it is the same row however often the controls around it
/// are drawn.
struct TVPlayerChannelRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.row == new.row }

    /// The cards that open the list, before the first channel and after the last.
    private static let earlier = "all.earlier", later = "all.later"

    let row: TVPlayerShelfRow
    let store: LiveTVStore
    let focus: FocusState<TVPlayerShelfRow?>.Binding
    let place: TVPlayerCollectionPlace
    let select: (LiveTVChannel) -> Void
    /// The list, opened in the row's group at the channel the row stopped at.
    let showList: (LiveTVPlayerRows.Neighbours.Scope, String) -> Void
    /// The card of the channel that already plays.
    let close: () -> Void
    /// A card's panel opened or closed. The controls have to stay behind it.
    let onPanel: (Bool) -> Void
    let onMove: () -> Void
    @State private var openPanel: UUID?
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction

    private var rows: LiveTVPlayerRows { store.stream.rows }
    private var current: String? { row == .neighbours ? store.stream.channel?.id : nil }
    private var channels: [LiveTVOnNowItem] { row == .recentChannels ? rows.recent : rows.neighbours?.items ?? [] }

    var body: some View {
        LiveTVNow(store: store) { now in
            TVPlayerCollection(
                shape: .row(card: TVPlayerChannelCardCell.size), items: items(at: now), start: current, place: place,
                onFocus: { _ in onMove() }, onSelect: open, onHold: showPanel
            )
        }
        .focused(focus, equals: row)
        .onDisappear {
            // The controls went away under the panel, such as with the stream.
            guard let openPanel else { return }
            TVActionMenuPresenter.shared.close(openPanel)
            onPanel(false)
        }
    }

    private func items(at now: Date) -> [TVPlayerItem] {
        let format = store.format(locale: locale), current = current
        var items = channels.map {
            TVPlayerItem(id: $0.id, content: .channelCard(TVPlayerChannelFace(
                item: $0.at(now), isWatching: $0.id == current, now: now.halfMinute, format: format
            )))
        }
        if row == .neighbours, let neighbours = rows.neighbours {
            let scope = neighbours.scope.name
            if neighbours.hasEarlier { items.insert(TVPlayerItem(id: Self.earlier, content: .allChannels(scope: scope)), at: 0) }
            items.append(TVPlayerItem(id: Self.later, content: .allChannels(scope: scope)))
        }
        return items
    }

    private func open(_ id: String) {
        if let item = channels.first(where: { $0.id == id }) {
            if id == current { close() } else { select(item.channel) }
        } else if let neighbours = rows.neighbours, let end = id == Self.earlier ? channels.first : channels.last {
            showList(neighbours.scope, end.id)
        }
    }

    private func showPanel(of id: String, onFocusReturned: @escaping () -> Void) -> Bool {
        guard let item = channels.first(where: { $0.id == id }) else { return false }
        let menuID = UUID()
        // The card leaves once focus is back on it, which then goes to the next.
        var removes = false
        let isOpen = TVActionMenuPresenter.shared.presentPanel(
            id: menuID, locale: locale, layoutDirection: direction,
            onFocusReturned: {
                onFocusReturned()
                openPanel = nil
                onPanel(false)
                if removes { rows.removeRecent(id, store: store) }
            }
        ) { menu in
            TVPlayerChannelPanel(
                store: store, listed: item, isWatching: id == current, format: store.format(locale: locale), menu: menu,
                watch: { select(item.channel) },
                removeRecent: row == .recentChannels ? { removes = true } : nil,
                close: { TVActionMenuPresenter.shared.close(menuID, then: $0) }
            )
        }
        if isOpen {
            openPanel = menuID
            onPanel(true)
        }
        return isOpen
    }
}

/// A fact about what plays, such as its picture or sound.
struct TVPlayerFact: Identifiable {
    let label: LocalizedStringResource
    let value: String
    var id: String { label.key }
}

/// What plays in a few lines. Select opens all of it.
struct TVPlayerInfoRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool {
        old.overview == new.overview && old.time == new.time && old.version == new.version
    }

    /// Changes with what `facts` can't observe by itself.
    let version: String
    let overview: String?
    /// When a channel's program is on.
    var time: String?
    /// Read here, so that stats which change each second redraw only this row.
    let facts: () -> [TVPlayerFact]
    let focus: FocusState<TVPlayerShelfRow?>.Binding
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 70) {
            VStack(alignment: .leading, spacing: 14) {
                if let overview, !overview.isEmpty {
                    Text(verbatim: overview).font(.system(size: 26)).lineSpacing(5).lineLimit(4)
                        .foregroundStyle(.white.opacity(0.86))
                }
                HStack(spacing: 16) {
                    if let time { Text(verbatim: time) }
                    WhileFocused { Text(.playerInfoSelectForDetails) }
                }
                .font(.system(size: 22, weight: .medium)).foregroundStyle(.white.opacity(0.74))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TVPlayerFactList(facts: facts(), size: 25).frame(width: 760)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background { WhileFocused { RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.white.opacity(0.13)) } }
        .contentShape(Rectangle())
        .focusable()
        .focused(focus, equals: .info)
        .focusEffectDisabled()
        .onTapGesture(perform: action)
        .padding(.horizontal, TVPlayerMetrics.margin - 20)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private struct WhileFocused<Content: View>: View {
        @ViewBuilder let content: Content
        @Environment(\.isFocused) private var isFocused

        var body: some View { content.opacity(isFocused ? 1 : 0) }
    }
}

struct TVPlayerFactList: View {
    let facts: [TVPlayerFact]
    let size: CGFloat

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 30, verticalSpacing: size * 0.35) {
            ForEach(facts) { fact in
                GridRow {
                    Text(fact.label).foregroundStyle(.white.opacity(0.66))
                    Text(verbatim: fact.value).fontWeight(.medium).monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .lineLimit(1)
            }
        }
        .font(.system(size: size))
        .foregroundStyle(.white)
    }
}

/// Everything about what plays, with its stats.
struct TVPlayerDetailsSheet: View {
    let title: String
    let lines: [String]
    let overview: String?
    let stats: () -> PlaybackStats?
    let onClose: () -> Void

    var body: some View {
        HUDScrollablePane(accessibilityLabel: .playerHudInfoDetails, maxHeight: 700) {
            HStack(alignment: .top, spacing: 80) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: title).font(.system(size: 46, weight: .bold)).lineLimit(3)
                    ForEach(lines, id: \.self) {
                        Text(verbatim: $0).font(.system(size: 26)).foregroundStyle(.white.opacity(0.72))
                    }
                    if let overview, !overview.isEmpty {
                        Text(verbatim: overview).font(.system(size: 28)).lineSpacing(8).padding(.top, 18)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let stats = stats() { PlaybackStatsPanel(stats: stats, usesTVTypography: true) }
                }
                .frame(width: 640)
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 48)
        .tvPlayerGlassPanel(tint: .black.opacity(0.5))
        .padding(.horizontal, 160)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onExitCommand(perform: onClose)
        // Select leads back too, since nothing in here can be chosen.
        .onTapGesture(perform: onClose)
    }
}
#endif
