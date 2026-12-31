#if os(tvOS)
import SwiftUI

/// What a held Select on a channel card opens: what is on, what follows, and
/// what can be done with the channel.
struct TVPlayerChannelPanel: View {
    private enum Action: Hashable { case watch, favorite, removeRecent }

    let store: LiveTVStore
    /// The card's own data, shown until the rest is read.
    let listed: LiveTVOnNowItem
    let isWatching: Bool
    let format: LiveTVFormat
    let menu: TVActionMenuPresenter.Menu
    let watch: () -> Void
    /// Nil for a card of another row.
    let removeRecent: (() -> Void)?
    /// Closes the panel, then runs what it is given.
    let close: ((() -> Void)?) -> Void

    @State private var preview = LiveTVChannelPreview()
    @State private var isRead = false
    @State private var isFavorite: Bool
    @FocusState private var focused: Action?

    init(
        store: LiveTVStore, listed: LiveTVOnNowItem, isWatching: Bool, format: LiveTVFormat,
        menu: TVActionMenuPresenter.Menu, watch: @escaping () -> Void, removeRecent: (() -> Void)?,
        close: @escaping ((() -> Void)?) -> Void
    ) {
        self.store = store
        self.listed = listed
        self.isWatching = isWatching
        self.format = format
        self.menu = menu
        self.watch = watch
        self.removeRecent = removeRecent
        self.close = close
        _isFavorite = State(initialValue: listed.channel.favorite)
    }

    private var actions: [Action] { (isWatching ? [] : [.watch]) + [.favorite] + (removeRecent == nil ? [] : [.removeRecent]) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
            VStack(alignment: .leading, spacing: 0) {
                about
                buttons.padding(.top, 34)
            }
            .padding(.horizontal, 56)
            .padding(.vertical, 48)
            .frame(width: 1080, alignment: .leading)
            // Flat: glass would sample the video under it in every frame.
            .background(Color(white: 0.09), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 1))
        }
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onExitCommand { close(nil) }
        .task {
            await preview.read(listed.id, store: store, after: .zero)
            isRead = true
        }
    }

    private var about: some View {
        let item = preview.item ?? listed
        let card = LiveTVOnNowCard(item)
        let program = item.now?.program
        let time = card.start.flatMap { start in card.end.map { format.zonedTimeRange(start, $0) } }
        let facts = [card.isUnlisted ? nil : time, card.year.map { LocaleFormat.integer($0, locale: format.locale) }, card.rating]
        let overview = program.flatMap { preview.programs[$0.id]?.description ?? $0.description } ?? card.overview
        let following = (item.upcoming ?? [item.next].compactMap { $0 }).map(\.program).filter(\.hasListing).prefix(2)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                LiveTVChannelTile(channel: item.channel, size: 52)
                if let number = item.channel.number, !number.isEmpty { Text(verbatim: number).fontWeight(.bold).monospacedDigit() }
                Text(verbatim: item.channel.name)
            }
            .font(.system(size: 27, weight: .medium))
            .lineLimit(1)
            Text(verbatim: card.playerTitle(format)).font(.system(size: 44, weight: .bold)).lineLimit(2).padding(.top, 16)
                .accessibilityAddTraits(.isHeader)
            if let line = program.flatMap(format.episodeLine) {
                Text(verbatim: line).font(.system(size: 27, weight: .medium)).lineLimit(1).padding(.top, 6)
            }
            Text(verbatim: facts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")) // i18n-ignore: punctuation
                .font(.system(size: 26, weight: .medium)).foregroundStyle(.white.opacity(0.76)).lineLimit(1).padding(.top, 6)
            if let overview, !overview.isEmpty {
                Text(verbatim: overview).font(.system(size: 27)).lineSpacing(5).lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.white.opacity(0.88)).padding(.top, 14)
            } else if !isRead, !card.isUnlisted {
                // Its room, so that the buttons hardly move once it is read.
                Color.clear.frame(height: 76).padding(.top, 14)
            }
            if !following.isEmpty {
                Text(.homeAddRowSectionSchedule)
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(.white.opacity(0.72)).padding(.top, 24)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 5) {
                    ForEach(Array(following)) { entry in
                        GridRow {
                            Text(verbatim: format.time(entry.startAt)).foregroundStyle(.white.opacity(0.72)).monospacedDigit()
                            Text(verbatim: entry.title).fontWeight(.semibold).lineLimit(1)
                        }
                    }
                }
                .font(.system(size: 25))
                .padding(.top, 5)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        HStack(spacing: 14) {
            ForEach(actions, id: \.self) { action in
                TVPlayerButton(
                    title: title(action), systemImage: symbol(action), focus: $focused, target: action,
                    identifier: "player.channel.\(action)",
                    // While Select is still down the panel is only drawn.
                    isLit: !menu.hasFocus && action == actions.first, allowsFocus: menu.hasFocus
                ) { run(action) }
            }
        }
        .focusSection()
        .defaultFocus($focused, actions.first)
        .onChange(of: menu.hasFocus) { _, hasFocus in if hasFocus { focused = actions.first } }
    }

    private func title(_ action: Action) -> LocalizedStringResource {
        switch action {
        case .watch: .tvDetailWatch
        case .favorite: isFavorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite
        case .removeRecent: .tvPlayerRemoveRecent
        }
    }

    private func symbol(_ action: Action) -> String {
        switch action {
        case .watch: "play.fill"
        case .favorite: isFavorite ? "star.fill" : "star"
        case .removeRecent: "xmark"
        }
    }

    private func run(_ action: Action) {
        let id = listed.id
        switch action {
        case .watch: close(watch)
        case .favorite:
            isFavorite.toggle()
            let favorite = isFavorite
            Task {
                await store.setFavorite(channelId: id, favorite: favorite)
                // Refused: the rows hold what it is now.
                if let known = store.stream.rows.item(id)?.channel.favorite, isFavorite == favorite { isFavorite = known }
            }
        case .removeRecent: close(removeRecent)
        }
    }
}
#endif
