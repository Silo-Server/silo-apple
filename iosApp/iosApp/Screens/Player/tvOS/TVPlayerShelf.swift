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

/// Rows one above the other, one at a time in view. Focus is native: each row
/// is a section that is entered at the card it was left from.
struct TVPlayerShelf<Row: View>: View {
    let rows: [TVPlayerShelfRow]
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    let title: (TVPlayerShelfRow) -> Text
    /// Where a row is entered the first time.
    let entry: (TVPlayerShelfRow) -> TVPlayerShelfFocus?
    let onBack: () -> Void
    @ViewBuilder let row: (TVPlayerShelfRow) -> Row
    @State private var left: [TVPlayerShelfRow: TVPlayerShelfFocus] = [:]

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
                            row(id)
                                .focusSection()
                                .defaultFocus(focus, left[id] ?? entry(id), priority: .userInitiated)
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
            .onChange(of: focus.wrappedValue) { _, now in
                if let now { left[now.row] = now }
                let target = now?.row ?? rows.first
                guard let target else { return }
                withAnimation(.easeOut(duration: 0.24)) { proxy.scrollTo(target, anchor: .top) }
            }
        }
        .onExitCommand(perform: onBack)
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

/// Draws a card white while it has focus, as every control of the player is.
private struct TVPlayerCardStyle: ButtonStyle {
    var isCurrent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isCurrent: isCurrent)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let isCurrent: Bool
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
            configuration.label
                .foregroundStyle(isFocused ? Color.black : .white)
                .background(shape.fill(isFocused ? Color.white : isCurrent ? .white.opacity(0.2) : Color(white: 0.16).opacity(0.9)))
                .overlay(shape.stroke(.white.opacity(isFocused ? 0 : isCurrent ? 0.4 : 0.14), lineWidth: 1))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .focusEffectDisabled()
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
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

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            VStack(alignment: .leading, spacing: 0) {
                picture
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
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        }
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
        @Environment(\.isFocused) private var isFocused

        var body: some View {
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

/// Recent Channels and the channels around the one playing.
struct TVPlayerChannelRow: View {
    let row: TVPlayerShelfRow
    let store: LiveTVStore
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    let select: (LiveTVChannel) -> Void
    /// The list, opened in the row's group at the channel the row stopped at.
    let showList: (LiveTVPlayerRows.Neighbours.Scope, String) -> Void
    /// The card of the channel that already plays.
    let close: () -> Void
    @Environment(\.locale) private var locale

    private var rows: LiveTVPlayerRows { store.stream.rows }

    var body: some View {
        let format = store.format(locale: locale)
        let current = store.stream.channel?.id
        LiveTVNow(store: store) { now in
            if row == .recentChannels {
                TVPlayerCardRow {
                    ForEach(rows.recent) { card($0, isWatching: false, now: now, format: format) }
                }
            } else if let neighbours = rows.neighbours {
                TVPlayerCardRow(start: current.map { TVPlayerShelfFocus(row: row, item: $0) }) {
                    if neighbours.hasEarlier, let first = neighbours.items.first { all(neighbours, from: first, at: "earlier") }
                    ForEach(neighbours.items) { card($0, isWatching: $0.id == current, now: now, format: format) }
                    if let last = neighbours.items.last { all(neighbours, from: last, at: "later") }
                }
            }
        }
    }

    private func card(_ item: LiveTVOnNowItem, isWatching: Bool, now: Date, format: LiveTVFormat) -> some View {
        let target = TVPlayerShelfFocus(row: row, item: item.id)
        return TVPlayerChannelCard(item: item.at(now), isWatching: isWatching, now: now, format: format) {
            if isWatching { close() } else { select(item.channel) }
        }
        .focused(focus, equals: target)
        .id(target)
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
struct TVPlayerInfoRow: View {
    let overview: String?
    /// When a channel's program is on.
    var time: String?
    /// Read here, so that stats which change each second redraw only this row.
    let facts: () -> [TVPlayerFact]
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    let action: () -> Void

    var body: some View {
        let isFocused = focus.wrappedValue == .info
        HStack(alignment: .top, spacing: 70) {
            VStack(alignment: .leading, spacing: 14) {
                if let overview, !overview.isEmpty {
                    Text(verbatim: overview).font(.system(size: 26)).lineSpacing(5).lineLimit(4)
                        .foregroundStyle(.white.opacity(0.86))
                }
                HStack(spacing: 16) {
                    if let time { Text(verbatim: time) }
                    Text(.playerInfoSelectForDetails).opacity(isFocused ? 1 : 0)
                }
                .font(.system(size: 22, weight: .medium)).foregroundStyle(.white.opacity(0.74))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            TVPlayerFactList(facts: facts(), size: 25).frame(width: 760)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(.white.opacity(isFocused ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .contentShape(Rectangle())
        .focusable()
        .focused(focus, equals: .info)
        .focusEffectDisabled()
        .onTapGesture(perform: action)
        .padding(.horizontal, TVPlayerMetrics.margin - 20)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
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
