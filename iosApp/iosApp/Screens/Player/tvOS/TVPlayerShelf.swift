#if os(tvOS)
import SwiftUI

/// The rows under the player's buttons, in the order they stand.
enum TVPlayerShelfRow: Hashable {
    case chapters, upNext, recentChannels, neighbours, info
}

struct TVPlayerShelfFocus: Hashable {
    let row: TVPlayerShelfRow
    var item = ""

    static let info = TVPlayerShelfFocus(row: .info)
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
private final class TVPlayerShelfPlaces {
    var left: [TVPlayerShelfRow: TVPlayerShelfFocus] = [:]
}

/// Rows one above the other, one at a time in view. Focus is native: each row
/// is a section that is entered at the card it was left from.
struct TVPlayerShelf<Row: View>: View {
    let rows: [TVPlayerShelfRow]
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    let title: (TVPlayerShelfRow) -> Text
    /// Where a row is entered the first time.
    let entry: (TVPlayerShelfRow) -> TVPlayerShelfFocus?
    /// A panel over the rows has focus, and they wait as they are.
    var isHeld = false
    /// The row the controls open on, which has to be there for it.
    var opensOn: TVPlayerShelfRow?
    let onBack: () -> Void
    @ViewBuilder let row: (TVPlayerShelfRow) -> Row
    @State private var places = TVPlayerShelfPlaces()
    /// The row with focus. The card in it changes far more often.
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
                                    .defaultFocus(focus, places.left[id] ?? entry(id), priority: .userInitiated)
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
            .background { TVFocusReader(focus: focus) { old, now in
                if let now { places.left[now.row] = now }
                // Along a row the shelf already stands where it should.
                guard old?.row != now?.row else { return }
                // Behind a panel it stays the row that opened it.
                if now != nil || !isHeld { current = now?.row }
                guard now != nil || !isHeld, let target = now?.row ?? rows.first else { return }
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

/// Cards side by side that run off both edges of the screen.
struct TVPlayerCardRow<Content: View>: View {
    /// Shown first, before anything has focus.
    var start: TVPlayerShelfFocus?
    var spacing: CGFloat = 24
    @ViewBuilder let content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: spacing) { content }
                    .padding(.vertical, 12)
            }
            .contentMargins(.horizontal, TVPlayerMetrics.margin, for: .scrollContent)
            .scrollClipDisabled()
            .onChange(of: start, initial: true) { _, start in
                if let start { proxy.scrollTo(start, anchor: .center) }
            }
        }
    }
}

/// Draws a card white while it has focus, as every control of the player is. The
/// highlight snaps: a fade would draw the text anew in every frame of it.
private struct TVPlayerCardStyle: ButtonStyle {
    var isCurrent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isCurrent: isCurrent)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let isCurrent: Bool
        @Environment(\.isFocused) private var hasFocus
        @Environment(\.isTVMenuOpen) private var isPanelOpen

        var body: some View {
            let isFocused = hasFocus || isPanelOpen
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            configuration.label
                .foregroundStyle(isFocused ? Color.black : .white)
                .background(shape.fill(isFocused ? Color.white : isCurrent ? .white.opacity(0.2) : Color(white: 0.15)))
                .overlay(shape.stroke(.white.opacity(isFocused ? 0 : isCurrent ? 0.4 : 0.14), lineWidth: 1))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .focusEffectDisabled()
        }
    }
}

/// Rings the picture of a card while it has focus. Its text stays on the shade.
private struct TVPlayerPictureStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.focusEffectDisabled().scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// A 16:9 picture with a title and a line under it.
struct TVPlayerPictureCard<Picture: View>: View {
    let title: String
    var caption: String?
    var badge: String?
    var isCurrent = false
    var isDimmed = false
    let action: () -> Void
    @ViewBuilder let picture: Picture

    var body: some View {
        Button(action: action) {
            Face(title: title, caption: caption, badge: badge, isCurrent: isCurrent, isDimmed: isDimmed, picture: picture)
        }
        .buttonStyle(TVPlayerPictureStyle())
        .accessibilityLabel(Text(verbatim: [title, badge, caption].compactMap { $0 }.joined(separator: ", ")))
    }

    private struct Face: View {
        let title: String
        let caption: String?
        let badge: String?
        let isCurrent: Bool
        let isDimmed: Bool
        let picture: Picture
        @Environment(\.isFocused) private var isFocused
        /// Pictures are only read for cards that have been on screen.
        @State private var wasSeen = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    if wasSeen { picture } else { Color.clear.onScrollVisibilityChange(threshold: 0.01) { if $0 { wasSeen = true } } }
                }
                    .frame(width: 300, height: 169)
                    .background(Color(white: 0.13))
                    .overlay(alignment: .bottomTrailing) {
                        if let badge {
                            Text(verbatim: badge)
                                .font(.system(size: 20, weight: .semibold)).monospacedDigit()
                                .padding(.horizontal, 9).padding(.vertical, 3)
                                .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 7))
                                .padding(10)
                        }
                    }
                    .clipShape(shape)
                    .overlay {
                        if isFocused {
                            shape.inset(by: -6).stroke(.white, lineWidth: 6)
                        } else if isCurrent {
                            shape.strokeBorder(.white.opacity(0.65), lineWidth: 3)
                        }
                    }
                Text(verbatim: title).font(.system(size: 24, weight: .semibold)).padding(.top, 12)
                Text(verbatim: caption ?? " ").font(.system(size: 21)).foregroundStyle(.white.opacity(0.7)).padding(.top, 3)
            }
            .lineLimit(1)
            .frame(width: 300, alignment: .leading)
            .foregroundStyle(.white)
            .opacity(isDimmed ? (isFocused ? 0.75 : 0.46) : 1)
        }
    }
}

/// A time and a title, for chapters without pictures.
struct TVPlayerTextCard: View {
    let title: String
    let time: String
    var caption: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Text(verbatim: time).monospacedDigit()
                    Spacer(minLength: 0)
                    if let caption { Text(verbatim: caption) }
                }
                .font(.system(size: 21, weight: .medium)).opacity(0.74).lineLimit(1)
                Text(verbatim: title).font(.system(size: 26, weight: .semibold)).lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(width: 330, height: 136, alignment: .topLeading)
        }
        .buttonStyle(TVPlayerCardStyle(isCurrent: caption != nil))
        .accessibilityLabel(Text(verbatim: [title, time, caption].compactMap { $0 }.joined(separator: ", ")))
    }
}

/// A channel and what is on it.
struct TVPlayerChannelCard: View {
    static let size = CGSize(width: 410, height: 226)
    let item: LiveTVOnNowItem
    let isWatching: Bool
    let now: Date
    let format: LiveTVFormat
    let action: () -> Void

    var body: some View {
        Button(action: action) { Face(item: item, isWatching: isWatching, now: now, format: format) }
            .buttonStyle(TVPlayerCardStyle(isCurrent: isWatching))
            .accessibilityAddTraits(isWatching ? .isSelected : [])
    }

    private struct Face: View {
        let item: LiveTVOnNowItem
        let isWatching: Bool
        let now: Date
        let format: LiveTVFormat
        @Environment(\.isFocused) private var hasFocus
        @Environment(\.isTVMenuOpen) private var isPanelOpen
        private var isFocused: Bool { hasFocus || isPanelOpen }
        /// Every card can take focus, but one that was never on screen is empty.
        @State private var wasSeen = false

        var body: some View {
            // The observer goes once it has done its part: it costs in every frame of a scroll.
            ZStack {
                if wasSeen { content } else { Color.clear.onScrollVisibilityChange(threshold: 0.01) { if $0 { wasSeen = true } } }
            }
            .frame(width: TVPlayerChannelCard.size.width, height: TVPlayerChannelCard.size.height, alignment: .topLeading)
        }

        @ViewBuilder private var content: some View {
            let card = LiveTVOnNowCard(item)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    LiveTVChannelTile(channel: item.channel, size: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.channel.name).font(.system(size: 26, weight: .semibold))
                        if let number = item.channel.number, !number.isEmpty {
                            Text(verbatim: number).font(.system(size: 21, weight: .medium)).monospacedDigit().opacity(0.74)
                        }
                    }
                }
                Text(verbatim: card.playerTitle(format)).font(.system(size: 27, weight: .semibold)).padding(.top, 15)
                Spacer(minLength: 0)
                if let start = card.start, let end = card.end, !card.isUnlisted {
                    LiveTVElapsed(
                        fraction: liveTVProgress(start: start, end: end, now: now), tint: .red, thickness: 5, onWhite: isFocused
                    )
                }
                Group {
                    if isWatching {
                        Text(.tvPlayerWatching)
                    } else if let end = card.end, !card.isUnlisted {
                        Text(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: end, at: now))))
                    } else {
                        Text(verbatim: " ")
                    }
                }
                .font(.system(size: 21, weight: .medium)).opacity(0.74).padding(.top, 8)
            }
            .lineLimit(1)
            .padding(.horizontal, 22)
            .padding(.vertical, 20)
            .frame(width: TVPlayerChannelCard.size.width, height: TVPlayerChannelCard.size.height, alignment: .topLeading)
        }
    }
}

extension LiveTVOnNowCard {
    /// What the player's lists call what is on.
    func playerTitle(_ format: LiveTVFormat) -> String {
        if isUnlisted { return AppLanguage.string(.tvGuideNoListings, locale: format.locale) }
        return heading ?? AppLanguage.string(.tvGuideNothingScheduled, locale: format.locale)
    }
}

/// Opens the whole channel list, at either end of the row it goes on from.
struct TVPlayerAllChannelsCard: View {
    let scope: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: "list.bullet").font(.system(size: 36, weight: .semibold)).padding(.bottom, 8)
                Text(.tvPlayerAllChannels).font(.system(size: 26, weight: .semibold))
                Text(verbatim: scope).font(.system(size: 21, weight: .medium)).opacity(0.74)
            }
            .lineLimit(1)
            .padding(.horizontal, 22)
            .frame(width: TVPlayerChannelCard.size.width, height: TVPlayerChannelCard.size.height, alignment: .leading)
        }
        .buttonStyle(TVPlayerCardStyle())
    }
}

/// Recent Channels and the channels around the one playing. Everything it shows
/// it reads itself, so it is the same row however often the controls around it
/// are drawn: a move of focus must not build all its cards again.
struct TVPlayerChannelRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.row == new.row }

    let row: TVPlayerShelfRow
    let store: LiveTVStore
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    let select: (LiveTVChannel) -> Void
    /// The list, opened in the row's group at the channel the row stopped at.
    let showList: (LiveTVPlayerRows.Neighbours.Scope, String) -> Void
    /// The card of the channel that already plays.
    let close: () -> Void
    /// A card's panel opened or closed. The controls have to stay behind it.
    let onPanel: (Bool) -> Void
    @Environment(\.locale) private var locale

    private var rows: LiveTVPlayerRows { store.stream.rows }

    var body: some View {
        let format = store.format(locale: locale)
        let current = store.stream.channel?.id
        LiveTVNow(store: store) { now in
            let shown = now.halfMinute
            if row == .recentChannels {
                TVPlayerCardRow {
                    ForEach(rows.recent) { card($0.at(now), isWatching: false, now: shown, format: format) }
                }
            } else if let neighbours = rows.neighbours {
                TVPlayerCardRow(start: current.map { TVPlayerShelfFocus(row: row, item: $0) }) {
                    if neighbours.hasEarlier, let first = neighbours.items.first { all(neighbours, from: first, at: "earlier") }
                    ForEach(neighbours.items) { card($0.at(now), isWatching: $0.id == current, now: shown, format: format) }
                    if let last = neighbours.items.last { all(neighbours, from: last, at: "later") }
                }
            }
        }
    }

    private func card(_ item: LiveTVOnNowItem, isWatching: Bool, now: Date, format: LiveTVFormat) -> some View {
        let target = TVPlayerShelfFocus(row: row, item: item.id)
        return TVPlayerChannelCard(item: item, isWatching: isWatching, now: now, format: format) {
            if isWatching { close() } else { select(item.channel) }
        }
        .tvCardPanel(onOpenChange: onPanel) { menu, dismiss in
            TVPlayerChannelPanel(
                store: store, listed: item, isWatching: isWatching, format: format, menu: menu,
                watch: { select(item.channel) }, removeRecent: row == .recentChannels ? { remove(item.id) } : nil, close: dismiss
            )
        }
        .focused(focus, equals: target)
        .id(target)
    }

    /// Focus goes to the card beside it first. It would leave the row with this one.
    private func remove(_ id: String) {
        let items = rows.recent
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let next = index + 1 < items.count ? items[index + 1] : items.dropLast().last {
            focus.wrappedValue = TVPlayerShelfFocus(row: row, item: next.id)
        }
        DispatchQueue.main.async { rows.removeRecent(id, store: store) }
    }

    private func all(_ neighbours: LiveTVPlayerRows.Neighbours, from item: LiveTVOnNowItem, at end: String) -> some View {
        let target = TVPlayerShelfFocus(row: row, item: end)
        return TVPlayerAllChannelsCard(scope: neighbours.scope.name) { showList(neighbours.scope, item.id) }
            .focused(focus, equals: target)
            .id(target)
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
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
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
