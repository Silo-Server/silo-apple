#if os(tvOS)
import SwiftUI

/// The tip about holding Up or Down, for each profile on this Apple TV. It goes
/// once the shortcut has opened the list a few times, or the viewer hides it.
struct LiveTVListTip {
    static let key = "liveTV.listTip.v1"
    /// One or two holds can be slow presses.
    static let holds = 3
    var defaults = SharedDefaults.shared
    var owner = LiveTVRecentStore().owner

    private var counts: [String: Int] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:]
    }

    var isNeeded: Bool { owner().map { (counts[$0] ?? 0) < Self.holds } ?? false }

    func noteHold() { save { $0 + 1 } }
    func hide() { save { _ in Self.holds } }

    private func save(_ change: (Int) -> Int) {
        guard isNeeded, let owner = owner() else { return }
        var counts = counts
        counts[owner] = change(counts[owner] ?? 0)
        if let data = try? JSONEncoder().encode(counts) { defaults.set(data, forKey: Self.key) }
    }
}

/// What opened the channel list. Only the button leaves the shortcut to learn.
enum LiveTVListOpener { case button, hold, other }

/// What the side menu can show the channels of.
enum LiveTVListScope: Hashable {
    case recent, favorites, all
    case collection(String)
    case group(String)
}

/// What the viewer narrowed the list to, for the next time it opens. The store
/// keeps the collection or group itself.
struct LiveTVListChoice {
    var search: String?
    var showsRecent = false
}

/// One entry of the side menu, or one icon of it while it is narrow.
enum LiveTVListEntry: Hashable {
    /// A section with more names than this holds one entry that lists them.
    static let most = 10

    case search
    case scope(LiveTVListScope)
    /// The type of program, which narrows any of the others.
    case kind
    case everyCollection, everyGroup
    case hideTips

    static func names(_ all: [String], inUse: String?, make: (String) -> LiveTVListScope, more: LiveTVListEntry) -> [LiveTVListEntry] {
        guard all.count > most else { return all.map { .scope(make($0)) } }
        return (inUse.map { [.scope(make($0))] } ?? []) + [more]
    }
}

/// What a channel shows now and next, read when the viewer rests on it.
@MainActor
@Observable
final class LiveTVChannelPreview {
    /// The most the server lists.
    static let upcoming = 5
    private(set) var item: LiveTVOnNowItem?
    private(set) var programs: [String: LiveTVProgram] = [:]

    /// Waits until the viewer rests. Steady steps through the list are about a
    /// third of a second apart, and each would ask the server twice.
    func read(_ id: String?, store: LiveTVStore, after rest: Duration = .milliseconds(400)) async {
        guard let id else { return item = nil }
        guard item?.id != id else { return }
        if rest > .zero { try? await Task.sleep(for: rest) }
        guard !Task.isCancelled else { return }
        await load(id, store: store)
    }

    /// When the channel shows something else: at the end of its program, or in a
    /// gap when the next one starts.
    private var changesAt: Date? {
        if let program = item?.now?.program, program.hasListing { return program.endAt }
        return item?.next?.program.startAt
    }

    /// Reads it, and again at each such moment while the viewer stays there.
    func follow(_ id: String?, store: LiveTVStore) async {
        await read(id, store: store)
        while !Task.isCancelled, let id, item?.id == id, let changesAt {
            // One that has passed already is asked for again in a while.
            let left = max(changesAt.timeIntervalSince(store.serverNow) + 1, 15)
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            await load(id, store: store)
        }
    }

    private func load(_ id: String, store: LiveTVStore) async {
        let page = try? await store.service.onNowPage(LiveTVOnNowQuery(limit: 1, channelId: id, upcoming: Self.upcoming))
        guard !Task.isCancelled, let found = page?.items.first, found.id == id else { return }
        item = found
        await describe(found.now?.program, store: store)
    }

    /// Lists leave a program's description out.
    func describe(_ program: LiveTVProgram?, store: LiveTVStore) async {
        guard let program, program.hasListing, program.description == nil, programs[program.id] == nil,
              let answer = try? await store.program(program.id), !Task.isCancelled else { return }
        programs[program.id] = answer
    }
}

/// The channel list of the Apple TV player: a side menu, the channels, and the
/// next programs of one of them in the same column. Focus is native. At each
/// border stands a gate, a control without a look, so that a swipe crosses it
/// as a click does.
struct LiveTVChannelBrowser: View {
    static let railWidth: CGFloat = 112
    static let wideRailWidth: CGFloat = 400
    static let listWidth: CGFloat = 668
    static let width = railWidth + listWidth

    let store: LiveTVStore
    let channelID: String?
    let select: (LiveTVChannel) -> Void
    var close: (() -> Void)?
    /// The list takes focus once the button that opened it is up. tvOS would
    /// run on through the rows with it.
    var isHeld = false
    /// The viewer opened it with the Channels button, so the shortcut is new to them.
    var showsTip = false
    /// Tells the picture's side what is selected.
    var onRest: (LiveTVOnNowItem?, LiveTVProgram?) -> Void = { _, _ in }
    var onHideTip: () -> Void = {}

    /// The channel the viewer was on last. Only the parts that follow it read
    /// it: the list itself is not drawn again when focus moves.
    @MainActor
    @Observable
    fileprivate final class Trail {
        var channel: String?
    }

    @MainActor
    private final class Lineup {
        private(set) var items: [LiveTVOnNowItem]?
        /// This drawing has rows in place of the button of an empty list, or the
        /// other way around, so what had focus goes away.
        var isReplaced = false
        /// `Trail.channel`, for the list, which must not follow it.
        let place = TVPlayerCollectionPlace()
        /// The row focus came to first. Another one is the viewer's own choice.
        var landing: String?
        /// The programs of the open schedule as they were drawn last.
        var schedule: [LiveTVProgram] = []
        /// Rows the store counts as on screen.
        var counted: Set<String> = []

        func take(_ new: [LiveTVOnNowItem]?) {
            if let items, items.isEmpty != new?.isEmpty { isReplaced = true }
            items = new
        }
    }

    private struct Listed: Equatable {
        let ids: [String]?
        let isChecking: Bool
    }

    private enum Pane: Equatable { case channels, kinds, groups, collections, schedule(LiveTVOnNowItem) }
    private enum Place: Hashable {
        /// The channels. Which of them has focus is their own business.
        case channels, entry(LiveTVListEntry), program(String), name(String), search, retry, loading
        case menuGate, listGate, scheduleGate
    }

    @State private var pane = Pane.channels
    @State private var isMenuOpen = false
    @State private var isSearching = false
    @State private var text = ""
    @State private var showsRecent = false
    @State private var recent: [LiveTVOnNowItem]?
    @State private var groups: [LiveTVGroup] = []
    @State private var names = ""
    /// The viewer chose what is listed, so an empty answer stands.
    @State private var hasChosen = false
    @State private var preparedPagedList = false
    /// Focus is in the column. While it is on its way there, tvOS would find
    /// the edge of the menu first, which leads back to where it came from.
    @State private var hasLanded = false
    @State private var replacements = 0
    /// The list opened while the server was still checking what is on.
    @State private var wasChecking = false
    @State private var trail = Trail()
    @State private var preview = LiveTVChannelPreview()
    @State private var lineup = Lineup()
    @FocusState private var focused: Place?
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction

    private var format: LiveTVFormat { store.format(locale: locale) }
    private var target: String? { store.playerListEntry ?? channelID }

    /// Read from the store once for each drawing. Focus asks for it many times.
    private var items: [LiveTVOnNowItem]? { lineup.items }

    private var currentItems: [LiveTVOnNowItem]? {
        if showsRecent {
            guard let kind = store.listing.kind else { return recent }
            return recent?.filter { $0.now?.program.programKind == kind }
        }
        // The first body runs before the initial onChange. A visible row in
        // the old page can claim focus before we ask for the tuned station.
        guard !store.usesLiveGuide || preparedPagedList else { return nil }
        return store.channelBrowserItems(search: store.usesLiveGuide ? "" : text)
    }

    var body: some View {
        let _ = lineup.take(currentItems), _ = replacements
        ZStack(alignment: .topLeading) {
            column
                .frame(width: Self.listWidth, alignment: .top)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(Color(red: 0.078, green: 0.082, blue: 0.098))
                // Drawn over it. Less opacity would draw the whole column apart first.
                .overlay { if isMenuOpen { Color.black.opacity(0.65).allowsHitTesting(false) } }
                .disabled(isMenuOpen)
                .overlay(alignment: .trailing) { Leaf { scheduleGate } }
                .padding(.leading, Self.railWidth)
            menu
        }
        .frame(width: Self.width, alignment: .topLeading)
        .environment(\.colorScheme, .dark)
        .disabled(isHeld)
        .onExitCommand(perform: back)
        .background {
            TVFocusReader(focus: $focused) { _, now in moved(to: now) }
            Follower(
                previewID: { previewID }, program: { restingProgram }, preview: preview, store: store, onRest: rest
            )
        }
        .onChange(of: store.usesLiveGuide, initial: true) { _, paged in
            // A card that opens the list at a channel says what to list.
            if !hasChosen, store.playerListEntry == nil, let choice = store.stream.listChoice {
                hasChosen = true
                isSearching = choice.search != nil
                text = choice.search ?? ""
                showsRecent = choice.showsRecent
            }
            if paged {
                store.closeChannelList()
                store.openPlayerList(at: target, search: text)
            } else {
                store.openPlayerList(at: nil)
                store.openChannelList()
            }
            preparedPagedList = paged
        }
        // One change for both, or an answer that also ends the check counts twice.
        .onChange(of: Listed(ids: items?.map(\.id), isChecking: store.isCheckingPrograms), initial: true) { _, now in
            checkScope(now.ids)
        }
        .onChange(of: items?.map(\.id), initial: true) { _, _ in
            guard lineup.isReplaced else { return }
            lineup.isReplaced = false
            // Focus goes to what is in the column now. On the edge of the side
            // menu it would open that.
            if focused != .search, !isMenuOpen, pane == .channels { hasLanded = false }
            // The edge was drawn closed for this, and has to be drawn again.
            replacements += 1
        }
        .onAppear {
            store.noteKindList(.player, onScreen: true)
        }
        .onDisappear {
            store.noteKindList(.player, onScreen: false)
            store.closeChannelList()
            store.playerListEntry = nil
            if hasChosen, store.stream.channel != nil {
                let search = isSearching && !LiveTVListing.terms(text).isEmpty ? text : nil
                store.stream.listChoice = LiveTVListChoice(search: search, showsRecent: showsRecent)
            }
            if !store.listing.search.isEmpty { store.search("") }
        }
        .task(id: store.lineupRevision) {
            let answer = await store.recentItems(besides: "", limit: LiveTVRecentStore.limit)
            guard !Task.isCancelled, answer.isWhole || !answer.items.isEmpty || recent == nil else { return }
            recent = answer.items
        }
        .task(id: store.usesLiveGuide ? store.lineupRevision ?? "" : nil) { await readGroups() }
        .onChange(of: items?.count) { _, _ in rest() }
        .task(id: text) {
            guard isSearching, store.usesLiveGuide, LiveTVListing.terms(text) != store.listing.search else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            store.search(text)
        }
    }

    // MARK: Moving between the columns

    private func moved(to now: Place?) {
        switch now {
        case .menuGate:
            if pane == .channels { openMenu() } else { returnToChannels() }
        case .listGate:
            closeMenu()
        case .scheduleGate:
            openSchedule()
        case .channels, .program, .name, .search, .retry: hasLanded = true
        // The edge of the menu stays closed until the rows have focus.
        case .entry, .loading, nil: break
        }
    }

    private func openMenu() {
        isMenuOpen = true
        focused = .entry(currentEntry)
        // The rows of the wide menu are only there after this update.
        DispatchQueue.main.async { if isMenuOpen { focused = .entry(currentEntry) } }
    }

    /// Reached by the gate beside the list, or by a click that finds it closed.
    private func openSchedule() {
        guard pane == .channels, !isMenuOpen else { return }
        if let id = trail.channel, let item = scheduleItem(id) {
            pane = .schedule(item)
            hasChosen = true
        } else if focused != .scheduleGate {
            // A click where there is no schedule leaves everything as it is.
            return
        }
        enterColumn()
    }

    private func back() {
        if isMenuOpen {
            closeMenu()
        } else if pane != .channels {
            returnToChannels()
        } else {
            close?()
        }
    }

    private func closeMenu() {
        isMenuOpen = false
        enterColumn()
    }

    private func returnToChannels() {
        pane = .channels
        enterColumn()
    }

    /// The column was disabled or replaced in this update. Claim once it is back.
    private func enterColumn() {
        hasLanded = false
        DispatchQueue.main.async {
            switch pane {
            case .channels:
                if let id = [trail.channel, target].compactMap({ $0 }).first(where: { id in items?.contains { $0.id == id } == true })
                    ?? items?.first?.id {
                    lineup.place.item = id
                    focused = .channels
                } else if isSearching {
                    focused = .search
                } else {
                    let isLoading = items == nil && store.onNowLoad != .failed
                    focused = isLoading ? .loading : .retry
                }
            case .kinds: focused = .name(store.listing.kind?.rawValue ?? Self.everyKind)
            case .groups: focused = .name(store.listing.group ?? groups.first?.name ?? "")
            case .collections: focused = .name(store.filter.collectionID ?? store.collections.first?.id ?? "")
            case .schedule: focused = .program(nowKey)
            }
        }
    }

    private func choose(_ scope: LiveTVListScope) {
        hasChosen = true
        isSearching = false
        text = ""
        if !store.listing.search.isEmpty { store.search("") }
        pane = .channels
        lineup.place.item = nil
        trail.channel = nil
        showsRecent = scope == .recent
        store.playerListEntry = nil
        switch scope {
        case .recent: break
        case .favorites: store.setFilter(.favorites)
        case .all: store.setFilter(.all)
        case .collection(let id): store.setFilter(.collection(id))
        case .group(let name): store.setFilter(.all, group: name)
        }
        landInList()
    }

    /// The rows take focus when they are there. Meanwhile it must not fall back
    /// into the menu. A list that was there already only needs to be told.
    private func landInList() {
        hasLanded = false
        isMenuOpen = false
        DispatchQueue.main.async {
            guard pane == .channels, !isMenuOpen, focused == nil, let items else { return }
            focused = items.isEmpty ? .retry : .channels
        }
    }

    private static let everyKind = "all"

    /// The type narrows whatever else is listed.
    private func choose(kind: LiveTVProgramKind?) {
        hasChosen = true
        pane = .channels
        lineup.place.item = nil
        trail.channel = nil
        store.playerListEntry = nil
        store.setKind(kind)
        landInList()
    }

    /// Opens on the channel playing. A filter that doesn't hold it gives way.
    private func checkScope(_ ids: [String]?) {
        guard let ids, let target, !hasChosen, !showsRecent, store.listing.search.isEmpty else { return }
        if ids.contains(target) { return hasChosen = true }
        // The server hasn't looked at every program yet, and is asked again.
        guard !store.isCheckingPrograms else { return wasChecking = true }
        guard scope != .all || store.listing.kind != nil else { return hasChosen = true }
        if wasChecking {
            // Meanwhile the list began at its top. The channel can be further down.
            wasChecking = false
            return store.openPlayerList(at: target)
        }
        store.openPlayerList(at: target, filter: .all)
    }

    private var scope: LiveTVListScope {
        if showsRecent { return .recent }
        if let group = store.listing.group { return .group(group) }
        switch store.filter {
        case .all: return .all
        case .favorites: return .favorites
        case .collection(let id): return .collection(id)
        }
    }

    private var currentEntry: LiveTVListEntry { isSearching ? .search : .scope(scope) }

    // MARK: The side menu

    private var collectionEntries: [LiveTVListEntry] {
        LiveTVListEntry.names(
            store.collections.map(\.id), inUse: store.filter.collectionID, make: LiveTVListScope.collection, more: .everyCollection
        )
    }

    private var groupEntries: [LiveTVListEntry] {
        LiveTVListEntry.names(groups.map(\.name), inUse: store.listing.group, make: LiveTVListScope.group, more: .everyGroup)
    }

    private var menu: some View {
        Group {
            if isMenuOpen { wideMenu } else { narrowMenu }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(red: 0.114, green: 0.122, blue: 0.145))
        .overlay(alignment: .trailing) { Rectangle().fill(.white.opacity(0.08)).frame(width: 1) }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isMenuOpen)
    }

    /// Each section is one icon.
    private var narrowMenu: some View {
        VStack(spacing: 6) {
            icon(.search, isOn: isSearching)
            if recent?.isEmpty == false { icon(.scope(.recent), isOn: !isSearching && scope == .recent) }
            icon(.scope(.favorites), isOn: !isSearching && scope == .favorites)
            icon(.scope(.all), isOn: !isSearching && scope == .all)
            if store.usesLiveGuide { icon(.kind, isOn: store.listing.kind != nil) }
            if !store.collections.isEmpty {
                separator
                icon(.everyCollection, isOn: !isSearching && !showsRecent && store.filter.collectionID != nil)
            }
            if !groups.isEmpty {
                separator
                icon(.everyGroup, isOn: !isSearching && !showsRecent && store.listing.group != nil)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 44)
        .frame(width: Self.railWidth)
        .accessibilityHidden(true)
        .overlay {
            Color.clear.contentShape(Rectangle())
                .focusable()
                .focused($focused, equals: .menuGate)
                .focusEffectDisabled()
                .disabled(!hasLanded || lineup.isReplaced)
                .accessibilityLabel(Text(.tvGuideFilterLabel))
        }
    }

    private var separator: some View {
        Rectangle().fill(.white.opacity(0.18)).frame(height: 1).padding(.horizontal, 30).padding(.vertical, 8)
    }

    private func icon(_ entry: LiveTVListEntry, isOn: Bool) -> some View {
        Image(systemName: symbol(entry))
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(.white.opacity(isOn ? 1 : 0.7))
            .frame(width: 80, height: 68)
            .background(.white.opacity(isOn ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var wideMenu: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 6) {
                row(.search)
                if recent?.isEmpty == false { row(.scope(.recent)) }
                row(.scope(.favorites))
                row(.scope(.all))
                if store.usesLiveGuide { row(.kind) }
                section(.tvCollectionsTitle, collectionEntries)
                section(.tvPlayerGroups, groupEntries)
                if showsTip {
                    separator
                    row(.hideTips)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 44)
        }
        .frame(width: Self.wideRailWidth)
        .focusSection()
        .defaultFocus($focused, .entry(currentEntry), priority: .userInitiated)
        .overlay(alignment: .trailing) {
            // Right leads back to the channels, over which the menu stands.
            Color.clear.frame(width: 1).contentShape(Rectangle())
                .focusable()
                .focused($focused, equals: .listGate)
                .focusEffectDisabled()
                .accessibilityHidden(true)
                .offset(x: 40)
                .padding(.trailing, -40)
        }
    }

    @ViewBuilder private func section(_ title: LocalizedStringResource, _ entries: [LiveTVListEntry]) -> some View {
        if !entries.isEmpty {
            Rectangle().fill(.white.opacity(0.18)).frame(height: 1).padding(.horizontal, 6).padding(.top, 14)
            Text(title)
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white.opacity(0.66))
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .accessibilityAddTraits(.isHeader)
            ForEach(entries, id: \.self) { row($0) }
        }
    }

    private func row(_ entry: LiveTVListEntry) -> some View {
        Button { open(entry) } label: {
            HStack(spacing: 22) {
                if hasIcon(entry) { Image(systemName: symbol(entry)).frame(width: 36) }
                name(entry).lineLimit(1)
                Spacer(minLength: 0)
                switch entry {
                case .kind: more(store.listing.kind.map { Text($0.name) })
                case .everyGroup: more(groups.count)
                case .everyCollection: more(store.collections.count)
                default: EmptyView()
                }
            }
            .font(.system(size: 28, weight: .semibold))
            .padding(.horizontal, 22)
            .frame(height: 66)
        }
        .buttonStyle(TVListRowStyle(isCurrent: entry == currentEntry))
        .focused($focused, equals: .entry(entry))
        .accessibilityAddTraits(entry == currentEntry ? .isSelected : [])
    }

    private func more(_ count: Int) -> some View {
        more(Text(verbatim: LocaleFormat.groupedCount(count, locale: locale)))
    }

    private func more(_ value: Text?) -> some View {
        HStack(spacing: 10) {
            value?.font(.system(size: 23)).monospacedDigit().lineLimit(1)
            Image(systemName: "chevron.forward").font(.system(size: 20, weight: .bold))
        }
        .opacity(0.7)
    }

    private func open(_ entry: LiveTVListEntry) {
        switch entry {
        case .search:
            hasChosen = true
            isSearching = true
            showsRecent = false
            pane = .channels
            store.setFilter(.all)
            hasLanded = false
            isMenuOpen = false
            DispatchQueue.main.async { focused = .search }
        case .scope(let scope): choose(scope)
        case .kind:
            pane = .kinds
            closeMenu()
        case .everyGroup:
            names = ""
            pane = .groups
            closeMenu()
        case .everyCollection:
            names = ""
            pane = .collections
            closeMenu()
        case .hideTips:
            onHideTip()
            closeMenu()
        }
    }

    private func hasIcon(_ entry: LiveTVListEntry) -> Bool {
        switch entry {
        case .search, .hideTips, .kind, .scope(.recent), .scope(.favorites), .scope(.all): true
        default: false
        }
    }

    private func symbol(_ entry: LiveTVListEntry) -> String {
        switch entry {
        case .search: "magnifyingglass"
        case .scope(.recent): "clock"
        case .scope(.favorites): "star"
        case .scope(.all): "list.bullet"
        case .kind: "line.3.horizontal.decrease"
        case .scope(.collection), .everyCollection: "square.stack"
        case .scope(.group), .everyGroup: "folder"
        case .hideTips: "xmark"
        }
    }

    private func name(_ entry: LiveTVListEntry) -> Text {
        switch entry {
        case .search: Text(.searchTitle)
        case .scope(let scope): title(scope)
        case .kind: Text(.webTvTypeFilterLabel)
        case .everyCollection: Text(.tvPlayerAllCollections)
        case .everyGroup: Text(.tvPlayerAllGroups)
        case .hideTips: Text(.tvPlayerHideTips)
        }
    }

    private func title(_ scope: LiveTVListScope) -> Text {
        switch scope {
        case .recent: Text(.setupRecent)
        case .favorites: Text(.tvGuideFavorites)
        case .all: Text(.tvPlayerAllChannels)
        case .collection(let id): Text(verbatim: store.collections.first { $0.id == id }?.name ?? "")
        case .group(let name): Text(verbatim: name)
        }
    }

    private func readGroups() async {
        guard store.usesLiveGuide else { return }
        let revision = store.lineupRevision
        if let known = store.stream.rows.groups, known.revision == revision { return groups = known.groups }
        var found: [LiveTVGroup] = []
        var cursor: String?
        var names = Set<String>(), cursors = Set<String>()
        repeat {
            guard let page = try? await SiloAPI.shared.apiV2Client.liveTVGroups(cursor: cursor), !Task.isCancelled else { return }
            // A lineup that changes between two pages can send a group twice.
            found += page.items.filter { names.insert($0.name).inserted }
            cursor = page.page?.hasMore == true ? page.page?.nextCursor : nil
            if let next = cursor, !cursors.insert(next).inserted { cursor = nil }
        } while cursor != nil && found.count < 5_000
        groups = found
        store.stream.rows.groups = (revision, found)
    }

    // MARK: The column

    @ViewBuilder private var column: some View {
        switch pane {
        case .channels: channels
        case .kinds: kinds
        case .groups:
            nameList(
                .tvPlayerAllGroups, prompt: .tvPlayerSearchGroups, groups.map { ($0.name, $0.name, $0.channelCount) },
                inUse: store.listing.group
            ) {
                choose(.group($0))
            }
        case .collections:
            nameList(
                .tvPlayerAllCollections, prompt: .searchTitle,
                store.collections.map { ($0.id, $0.name, $0.channelCount ?? $0.channelIds.count) },
                inUse: store.filter.collectionID
            ) { choose(.collection($0)) }
        case .schedule(let item): schedule(item)
        }
    }

    private func heading(_ title: Text, count: Int?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            title.lineLimit(1).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            if let count {
                Text(verbatim: LocaleFormat.groupedCount(count, locale: locale))
                    .font(.system(size: 24, weight: .medium)).monospacedDigit().opacity(0.68)
            }
        }
        .font(.system(size: 34, weight: .bold))
        .foregroundStyle(.white)
        .padding(.horizontal, 34)
        .padding(.top, 44)
        .padding(.bottom, 14)
        .frame(minHeight: 108)
    }

    private var channels: some View {
        VStack(spacing: 0) {
            if isSearching {
                field($text, prompt: .searchTitle)
            } else {
                heading(title(scope), count: count)
            }
            if let kind = store.listing.kind { kindLine(kind) }
            if let items {
                list(items)
            } else if store.onNowLoad == .failed {
                Button(.commonRetry) { store.showOnNow() }
                    .focused($focused, equals: .retry)
                    .frame(maxHeight: .infinity)
                    .task(id: isHeld) { claim(.retry) }
            } else {
                // Something has to hold focus for the menu and Back.
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .focusable()
                    .focused($focused, equals: .loading)
                    .focusEffectDisabled()
                    .onMoveCommand { if $0.inLayout(direction) == .left { openMenu() } }
                    .task(id: isHeld) { claim(.loading) }
            }
        }
    }

    /// For what stands in for the rows. Nothing takes focus while the button
    /// that opened the list is down.
    private func claim(_ place: Place) {
        if !isHeld, !isMenuOpen, focused != .search { focused = place }
    }

    /// How many channels are listed, once all of them are read.
    private var count: Int? {
        if store.listing.kind == nil, case .group(let name) = scope, let group = groups.first(where: { $0.name == name }) { return group.channelCount }
        guard let items else { return nil }
        if !showsRecent, store.usesLiveGuide, let page = store.onNow, page.hasMoreChannels || page.startOffset > 0 { return nil }
        return items.count
    }

    private func field(_ text: Binding<String>, prompt: LocalizedStringResource) -> some View {
        TextField(text: text, prompt: Text(prompt)) { Text(prompt) }
            .focused($focused, equals: .search)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .padding(.horizontal, 24)
            .padding(.top, 30)
            .padding(.bottom, 14)
    }

    @ViewBuilder private func list(_ items: [LiveTVOnNowItem]) -> some View {
        if items.isEmpty {
            empty.frame(maxHeight: .infinity, alignment: .top)
        } else {
            LiveTVNow(store: store) { now in
                TVPlayerCollection(
                    shape: .column(rowHeight: TVPlayerChannelRowCell.height),
                    items: items.map {
                        TVPlayerItem(id: $0.id, content: .channelRow(TVPlayerChannelFace(
                            item: $0.at(now), isWatching: $0.id == channelID, now: now.halfMinute, format: format
                        )))
                    },
                    start: target, place: lineup.place, onFocus: moved(toChannel:),
                    onSelect: { id in if let item = self.items?.first(where: { $0.id == id }) { select(item.channel) } },
                    onVisible: noteVisible
                )
            }
            .focused($focused, equals: .channels)
            .focusSection()
            .defaultFocus($focused, .channels, priority: .userInitiated)
            .onMoveCommand { if $0.inLayout(direction) == .right { openSchedule() } }
            .overlay(alignment: .bottom) { more }
            // A read of the rows below keeps one for the rows above from going out.
            .onChange(of: store.loadingMore) { _, _ in
                guard !showsRecent, focused == .channels else { return }
                store.loadEarlierRows(.onNow, focusedAt: self.items?.firstIndex { $0.id == lineup.place.item }, retry: false)
            }
            // The rows come while the list still opens, and tvOS can then drop
            // the claim. It takes none while the button that opened it is down.
            .task(id: isHeld) {
                for _ in 0..<8 where !isHeld && !isMenuOpen && (focused == nil || focused == .loading) {
                    focused = .channels
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled else { return }
                }
            }
            .onDisappear {
                for id in lineup.counted { store.noteOnNowCard(id, visible: false) }
                lineup.counted = []
            }
        }
    }

    /// While the rows below are read, or when that failed.
    @ViewBuilder private var more: some View {
        if !showsRecent, store.usesLiveGuide, store.loadingMore.contains(.onNow) {
            ProgressView().padding(.bottom, 20).allowsHitTesting(false)
        }
    }

    private func moved(toChannel id: String) {
        if trail.channel != id { trail.channel = id }
        // From here on the list stays as it is, also when the current channel
        // turns out not to be in it.
        if lineup.landing == nil { lineup.landing = id } else if lineup.landing != id, !hasChosen { hasChosen = true }
        if !hasLanded { hasLanded = true }
        guard !showsRecent, let index = items?.firstIndex(where: { $0.id == id }) else { return }
        store.loadEarlierRows(.onNow, focusedAt: index)
        // Each visit to the end asks again, also after a read that failed.
        if store.usesLiveGuide, let count = items?.count, index >= count - 6 {
            store.loadMore(.onNow, retry: store.moreFailed.contains(.onNow) && index == count - 1)
        }
    }

    /// Only rows on screen decide when the clock reads On Now again.
    private func noteVisible(_ id: String, _ isVisible: Bool) {
        if isVisible {
            guard store.usesLiveGuide, lineup.counted.insert(id).inserted else { return }
        } else {
            guard lineup.counted.remove(id) != nil else { return }
        }
        store.noteOnNowCard(id, visible: isVisible)
    }

    private var empty: some View {
        VStack(spacing: 20) {
            let hasKind = store.listing.kind != nil
            Text(hasKind && !store.isCheckingPrograms ? .webTvTypeFilterEmptyTitle : store.emptySearchTitle)
                .font(.system(size: 27)).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.8))
            // Something has to hold focus for the menu and Back.
            Button(hasKind ? .webTvTypeFilterAll : .tvPlayerAllChannels) {
                if hasKind { choose(kind: nil) } else { choose(.all) }
            }
            .focused($focused, equals: .retry)
        }
        .padding(.top, 60)
        .task(id: isHeld) {
            if isMenuOpen, focused != .search { hasLanded = true }
            claim(.retry)
        }
    }

    /// Under the heading or the search field: the type in use, whatever else is.
    private func kindLine(_ kind: LiveTVProgramKind) -> some View {
        Label { Text(kind.name) } icon: { Image(systemName: symbol(.kind)) }
            .font(.system(size: 24, weight: .medium))
            .foregroundStyle(.white.opacity(0.74))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 34)
            .padding(.top, isSearching ? 0 : -14)
            .padding(.bottom, 14)
    }

    private var kinds: some View {
        VStack(spacing: 0) {
            heading(Text(.webTvTypeFilterLabel), count: nil)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 5) {
                    kindRow(.webTvTypeFilterAll, nil)
                    ForEach(LiveTVProgramKind.allCases) { kindRow($0.name, $0) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 44)
            }
            .focusSection()
        }
    }

    private func kindRow(_ name: LocalizedStringResource, _ kind: LiveTVProgramKind?) -> some View {
        let isCurrent = store.listing.kind == kind
        return Button { choose(kind: kind) } label: {
            HStack {
                Text(name).lineLimit(1)
                Spacer(minLength: 12)
                if isCurrent { Image(systemName: "checkmark").font(.system(size: 24, weight: .bold)) }
            }
            .font(.system(size: 28, weight: .semibold))
            .padding(.horizontal, 20)
            .frame(height: 80)
        }
        .buttonStyle(TVListRowStyle(isCurrent: isCurrent))
        .focused($focused, equals: .name(kind?.rawValue ?? Self.everyKind))
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func nameList(
        _ title: LocalizedStringResource, prompt: LocalizedStringResource, _ all: [(id: String, name: String, count: Int)],
        inUse: String?, choose: @escaping (String) -> Void
    ) -> some View {
        let words = names.split(whereSeparator: \.isWhitespace)
        let shown = all.filter { entry in words.allSatisfy { entry.name.localizedStandardContains($0) } }
        return VStack(spacing: 0) {
            heading(Text(title), count: all.count)
            field($names, prompt: prompt).padding(.top, -24)
            ScrollViewReader { proxy in ScrollView(showsIndicators: false) {
                LazyVStack(spacing: 5) {
                    ForEach(shown, id: \.id) { entry in
                        Button { choose(entry.id) } label: {
                            HStack {
                                Text(verbatim: entry.name).lineLimit(1)
                                Spacer(minLength: 12)
                                Text(verbatim: LocaleFormat.integer(entry.count, locale: locale))
                                    .font(.system(size: 24)).monospacedDigit().opacity(0.7)
                            }
                            .font(.system(size: 28, weight: .semibold))
                            .padding(.horizontal, 20)
                            .frame(height: 80)
                        }
                        .buttonStyle(TVListRowStyle(isCurrent: entry.id == inUse))
                        .focused($focused, equals: .name(entry.id))
                        .accessibilityAddTraits(entry.id == inUse ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 44)
            }
            .onAppear {
                // A row far down is only built once it is scrolled to.
                guard let inUse, all.contains(where: { $0.id == inUse }) else { return }
                proxy.scrollTo(inUse, anchor: .center)
                DispatchQueue.main.async { focused = .name(inUse) }
            } }
            .focusSection()
        }
    }

    // MARK: Schedule

    private let nowKey = "now"

    private func hasSchedule(_ item: LiveTVOnNowItem) -> Bool { item.next?.program.hasListing == true }

    private func scheduleItem(_ id: String) -> LiveTVOnNowItem? {
        guard let item = items?.first(where: { $0.id == id }), hasSchedule(item) else { return nil }
        return preview.item?.id == id ? preview.item : item
    }

    /// The border to the schedule, there while the channel has one.
    @ViewBuilder private var scheduleGate: some View {
        if pane == .channels, !isMenuOpen, let id = restingChannel, let item = items?.first(where: { $0.id == id }), hasSchedule(item) {
            Color.clear.frame(width: 10).contentShape(Rectangle())
                .focusable()
                .focused($focused, equals: .scheduleGate)
                .focusEffectDisabled()
                .disabled(!hasLanded || lineup.isReplaced)
                .accessibilityHidden(true)
        }
    }

    private func upcoming(_ item: LiveTVOnNowItem) -> [LiveTVProgram] {
        let known = known(item)
        return (known.upcoming ?? [known.next].compactMap { $0 }).map(\.program)
    }

    private func watch(_ item: LiveTVOnNowItem) {
        if item.id == channelID { close?() } else { select(item.channel) }
    }

    /// One that starts leaves the list, unless it has focus: tvOS could take
    /// focus out of the schedule then.
    private func laterPrograms(_ item: LiveTVOnNowItem, at now: Date) -> [LiveTVProgram] {
        var programs = upcoming(item).filter { $0.startAt > now }
        if case .program(let id) = focused, id != nowKey, !programs.contains(where: { $0.id == id }),
           let held = lineup.schedule.first(where: { $0.id == id }) {
            programs.insert(held, at: 0)
        }
        lineup.schedule = programs
        return programs
    }

    /// The channel as it was read last. The schedule can stay open for long.
    private func known(_ item: LiveTVOnNowItem) -> LiveTVOnNowItem {
        preview.item?.id == item.id ? preview.item ?? item : item
    }

    private func schedule(_ item: LiveTVOnNowItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "chevron.backward").font(.system(size: 26, weight: .bold)).opacity(0.75)
                LiveTVChannelTile(channel: item.channel, size: 52)
                Text(verbatim: item.channel.name).font(.system(size: 34, weight: .bold)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 34)
            .padding(.top, 38)
            .padding(.bottom, 14)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView(showsIndicators: false) {
                LiveTVNow(store: store) { now in
                    VStack(spacing: 5) {
                        let card = LiveTVOnNowCard(known(item).at(now))
                        programRow(
                            nowKey, time: Text(.tvGuideOnNow), title: card.playerTitle(format),
                            trailing: card.end.map { Text(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: $0, at: now)))) }
                        ) { watch(item) }
                        ForEach(laterPrograms(item, at: now)) { program in
                            let minutes = Int(program.endAt.timeIntervalSince(program.startAt) / 60)
                            programRow(
                                program.id, time: Text(verbatim: format.time(program.startAt)), title: program.title,
                                trailing: Text(verbatim: format.duration(minutes: minutes))
                            ) { if program.startAt <= store.serverNow, store.serverNow < program.endAt { watch(item) } }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 44)
                }
            }
            .focusSection()
        }
    }

    private func programRow(
        _ id: String, time: Text, title: String, trailing: Text?, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                time.font(.system(size: 24, weight: .medium)).opacity(0.75).frame(width: 142, alignment: .leading)
                Text(verbatim: title).font(.system(size: 28, weight: .semibold))
                Spacer(minLength: 0)
                trailing?.font(.system(size: 24, weight: .medium)).opacity(0.75)
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 20)
            .frame(height: 92)
        }
        .buttonStyle(TVListRowStyle())
        .focused($focused, equals: .program(id))
    }

    // MARK: What the picture's side tells

    private var restingChannel: String? { trail.channel }

    private var previewID: String? {
        if case .schedule(let item) = pane { return item.id }
        return restingChannel ?? channelID
    }

    private var restingProgram: LiveTVProgram? {
        guard case .schedule(let item) = pane, case .program(let id) = focused else { return nil }
        return upcoming(item).first { $0.id == id }
    }

    /// Follows the viewer and reads what the text under the picture shows.
    private struct Follower: View {
        private struct Rest: Equatable { let channel: String?; let program: String? }
        let previewID: () -> String?
        /// Reads focus only while the schedule is open.
        let program: () -> LiveTVProgram?
        let preview: LiveTVChannelPreview
        let store: LiveTVStore
        let onRest: () -> Void

        var body: some View {
            let id = previewID()
            let program = program()
            Color.clear.frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .task(id: id) { await preview.follow(id, store: store) }
                .task(id: program?.id) { await preview.describe(program, store: store) }
                .onChange(of: Rest(channel: id, program: program?.id), initial: true) { _, _ in onRest() }
                .onChange(of: preview.item) { _, _ in onRest() }
                .onChange(of: preview.programs) { _, _ in onRest() }
        }
    }

    /// Built again only when its own condition changes.
    private struct Leaf<Content: View>: View {
        @ViewBuilder let content: () -> Content
        var body: some View { content() }
    }

    private func rest() {
        let listed = previewID.flatMap { id in items?.first { $0.id == id } }
        var item = preview.item?.id == previewID ? preview.item : listed
        if let now = item?.now?.program, let whole = preview.programs[now.id] {
            let summary = item?.now?.summary
            item?.now = LiveTVOnNowSlot(program: whole, summary: summary)
        }
        onRest(item, restingProgram.map { preview.programs[$0.id] ?? $0 })
    }
}

/// A row of the list or its menu, white with focus. The highlight snaps: a fade
/// would draw the text anew in every frame of it.
struct TVListRowStyle: ButtonStyle {
    var isCurrent = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, isCurrent: isCurrent) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let isCurrent: Bool
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            configuration.label
                .foregroundStyle(isFocused ? Color.black : .white)
                .background(shape.fill(isFocused ? .white : .white.opacity(isCurrent ? 0.12 : 0)))
                .contentShape(shape)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .focusEffectDisabled()
        }
    }
}

/// Under the picture: what the selected channel or program is about.
struct TVListPreview: View {
    let item: LiveTVOnNowItem?
    /// A later program picked in the schedule.
    let program: LiveTVProgram?
    let format: LiveTVFormat

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let item {
                let card = LiveTVOnNowCard(item)
                let shown = program ?? item.now?.program
                Text(verbatim: program?.title ?? card.playerTitle(format)).font(.system(size: 32, weight: .semibold)).lineLimit(1)
                let time = shown.flatMap { $0.hasListing ? format.zonedTimeRange($0.startAt, $0.endAt) : nil }
                Text(verbatim: [item.channel.name, time].compactMap { $0 }.joined(separator: " · ")) // i18n-ignore: punctuation
                    .font(.system(size: 24, weight: .medium)).foregroundStyle(.white.opacity(0.72)).lineLimit(1)
                if let about = shown?.description ?? (program == nil ? item.now?.summary?.overview : nil), !about.isEmpty {
                    Text(verbatim: about).font(.system(size: 25)).lineSpacing(4).lineLimit(program == nil ? 2 : 6)
                        .foregroundStyle(.white.opacity(0.86)).padding(.top, 5)
                }
                let next = (item.upcoming ?? [item.next].compactMap { $0 }).map(\.program).filter(\.hasListing).prefix(2)
                if program == nil, !next.isEmpty {
                    Text(.homeAddRowSectionSchedule)
                        .font(.system(size: 24, weight: .semibold)).foregroundStyle(.white.opacity(0.72)).padding(.top, 11)
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 5) {
                        ForEach(Array(next)) { entry in
                            GridRow {
                                Text(verbatim: format.time(entry.startAt)).foregroundStyle(.white.opacity(0.72)).monospacedDigit()
                                Text(verbatim: entry.title).fontWeight(.semibold).lineLimit(1)
                            }
                        }
                    }
                    .font(.system(size: 25))
                }
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(.leading, 30)
        .padding(.trailing, 60)
        .padding(.top, 26)
        .accessibilityElement(children: .combine)
    }
}

/// What is selected in the list. Only the text under the picture reads it, so
/// moving through the list leaves the player alone.
@MainActor
@Observable
private final class LiveTVListSelection {
    var item: LiveTVOnNowItem?
    var program: LiveTVProgram?
}

private struct LiveTVListSelectionView: View {
    let selection: LiveTVListSelection
    let format: LiveTVFormat

    var body: some View { TVListPreview(item: selection.item, program: selection.program, format: format) }
}

extension Date {
    /// For minutes left and progress. The same value for half a minute keeps a
    /// row that shows them from being drawn again each time focus moves.
    var halfMinute: Date { Date(timeIntervalSinceReferenceDate: (timeIntervalSinceReferenceDate / 30).rounded(.down) * 30) }
}

/// Puts the channel list on the left and the shrunk picture beside it.
struct LiveTVChannelsLayout: ViewModifier {
    private static let top: CGFloat = 96
    private static let screen = CGSize(width: 1920, height: 1080)
    private static let safe = CGSize(width: 80, height: 60)
    private static let picture = CGSize(
        width: screen.width - LiveTVChannelBrowser.width, height: (screen.width - LiveTVChannelBrowser.width) * 9 / 16
    )

    let store: LiveTVStore
    let channelID: String?
    @Binding var presented: Bool
    /// The button that opened the list is still down.
    var isHeld = false
    var opener = LiveTVListOpener.other
    let select: (LiveTVChannel) -> Void
    @State private var selection = LiveTVListSelection()
    @State private var showsTip = false
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var direction

    func body(content: Content) -> some View {
        if let channelID {
            content
                .environment(\.layoutDirection, direction)
                .frame(
                    maxWidth: presented ? Self.picture.width : .infinity, maxHeight: presented ? Self.picture.height : .infinity
                )
                .accessibilityHidden(presented)
                .disabled(presented)
                .padding(.leading, presented ? LiveTVChannelBrowser.width - Self.safe.width : 0)
                .padding(.trailing, presented ? -Self.safe.width : 0)
                .padding(.top, presented ? Self.top - Self.safe.height : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // Not beside it in a stack, which would grow with them and move the picture.
                .overlay(alignment: .topLeading) { if presented { beside } }
            .overlay(alignment: .topLeading) {
                if presented {
                    LiveTVChannelBrowser(
                        store: store, channelID: channelID,
                        select: { channel in
                            presented = false
                            if channel.id != channelID { select(channel) }
                        },
                        close: { presented = false }, isHeld: isHeld, showsTip: showsTip,
                        onRest: { item, program in
                            if selection.item != item { selection.item = item }
                            if selection.program != program { selection.program = program }
                        },
                        onHideTip: {
                            LiveTVListTip().hide()
                            showsTip = false
                        }
                    )
                    .environment(\.layoutDirection, direction)
                    .ignoresSafeArea()
                }
            }
            // The list stands on the physical left. It and the player keep
            // the language's own direction inside.
            .environment(\.layoutDirection, .leftToRight)
            .background(Color.black.ignoresSafeArea())
            // Also catch Menu while the list is waiting for its first
            // focusable result and no child can receive the press.
            .onExitCommand(perform: presented ? { presented = false } : nil)
            .onChange(of: presented, initial: true) { _, open in
                guard open else { return }
                selection.item = nil
                selection.program = nil
                if opener == .hold { LiveTVListTip().noteHold() }
                showsTip = opener == .button && LiveTVListTip().isNeeded
            }
        } else {
            content
        }
    }

    private var beside: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(.tvPlayerHoldTip).font(.system(size: 24, weight: .medium)).foregroundStyle(.white.opacity(0.6))
                .opacity(showsTip ? 1 : 0)
                .accessibilityHidden(!showsTip)
            .padding(.leading, 30)
            .frame(height: Self.top)
            Color.clear.frame(height: Self.picture.height)
            LiveTVListSelectionView(selection: selection, format: store.format(locale: locale))
            Spacer(minLength: 0)
        }
        .environment(\.layoutDirection, direction)
        .frame(width: Self.picture.width)
        .padding(.leading, LiveTVChannelBrowser.width)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
#endif
