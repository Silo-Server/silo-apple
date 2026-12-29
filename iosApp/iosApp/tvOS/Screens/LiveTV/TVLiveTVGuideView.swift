#if os(tvOS)
import SwiftUI

enum TVLiveTVPanel: Hashable {
    case filters, search
}

extension LiveTVStore {
    /// A failed search within Favorites or a collection should return to
    /// that same list. The next Clear removes the scope itself.
    var tvClearLabel: LocalizedStringResource {
        listing.search.isEmpty ? .filtersClear : .settingsSearchClear
    }

    func clearTVSearchOrFilters() {
        if listing.search.isEmpty { clearFilters() } else { search("") }
    }
}

extension LiveTVGuideViewChoice {
    var tvTitle: LocalizedStringResource { self == .onNow ? .tvViewOnNow : .tvGuideGuide }
    var tvSymbol: String { self == .onNow ? "square.grid.2x2" : "tablecells" }
}

private extension LiveTVGuideBlock {
    /// The same metadata as On Now, without attributing one short program's
    /// artwork or rating to an entire group of programs.
    func tvCard(on channel: LiveTVChannel, summary: LiveTVProgramSummary?) -> LiveTVOnNowCard? {
        guard let program = detailProgram else { return nil }
        let slot = LiveTVOnNowSlot(program: program, summary: summary)
        return LiveTVOnNowCard(LiveTVOnNowItem(channel: channel, now: slot))
    }
}

/// A tune from Channels can land outside the guide's current page or filter.
/// Preserve that filter and fall back to the launching row if needed.
struct TVLiveTVListingEntry: Equatable {
    var channelID: String?
    var previousID: String?
    /// The instant the viewer was looking at. Nil for what is on now.
    var time: Date?
    /// Where the channel stood in the whole list, for a neighbour once it is gone.
    var position = 0
    /// The time lay ahead when the viewer left. Once it has come, the place is now.
    var wasAhead = false
    /// The viewer was on a program. The guide opens on the channel otherwise.
    var onProgram = false
    static let first = Self()

    /// The channel a list is read around when its rows do not hold it.
    var opensAt: String? { channelID ?? previousID }

    /// The index to enter `items` at. They begin at `start` in the whole list.
    func destination<Item: Identifiable>(in items: [Item], from start: Int = 0) -> Int? where Item.ID == String {
        guard !items.isEmpty else { return nil }
        if let channelID, let index = items.firstIndex(where: { $0.id == channelID }) { return index }
        if let previousID, let index = items.firstIndex(where: { $0.id == previousID }) { return index }
        return min(max(0, position - start), items.count - 1)
    }

    func hasCome(by now: Date) -> Bool {
        guard let time else { return false }
        return wasAhead && time <= now
    }
}

/// tvOS normally aims at a button's midpoint. For a long movie or a
/// six-hour gap, that can move the viewer hours forward on the next row.
/// Keep the same instant until a horizontal move selects another time.
struct TVLiveTVTimeFocus: Equatable {
    let time: Date

    init(time: Date) {
        self.time = time
    }

    init(block: LiveTVGuideBlock, previous: Self?, now: Date) {
        let interval = block.start..<block.end
        if let previous, interval.contains(previous.time) {
            time = previous.time
        } else {
            time = interval.contains(now) ? now : block.start
        }
    }

    func target(in visible: ArraySlice<LiveTVGuideBlock>) -> String? {
        visible.first { $0.start <= time && time < $0.end }?.id
    }
}

/// Native remote navigation. Focus previews a program, Select tunes what is
/// live, and Play/Pause opens details without changing the stream.
struct TVLiveTVGuideView: View {
    /// Focus hand-down token from `TVMainTabView`.
    var focusRequest: Int = 0
    var isTopMenuFocused: Bool = false
    let onTopMenuFocusRequest: () -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isTVPageBehindMenu) private var isBehindMenu

    var store = LiveTVStore.shared
    @State private var selection: LiveTVProgramSelection?
    /// What the details cover asked for, done once the cover has closed.
    @State private var afterDetails: (() -> Void)?
    @State private var showsCollections = false
    @State private var searchSelection: LiveTVChannel?
    /// A later program chosen in search, entered once the cover has closed.
    @State private var searchEntry: TVLiveTVListingEntry?
    private var showingPanel: Bool { store.tvPanel != nil || showsTimeChoices }
    private var filtered: Bool {
        store.filter != .all || store.listing.group != nil || !store.listing.search.isEmpty
    }
    @State private var showsTimeChoices = false
    @State private var scroll = LiveTVGridScroll()
    /// The block each channel shows now, by channel.
    @State private var onNow: [String: String] = [:]
    /// Kept, since the body would start it over each time it runs.
    @State private var clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    @State private var lastAppliedFocusRequest = 0
    @State private var didOpen = false
    @State private var pendingEntry: TVLiveTVListingEntry?
    @State private var lastChannel: String?
    @State private var following = Following()
    @State private var panelOrigin: Focus?
    @State private var panelScope: Scope?
    /// Back led from the list to the small player or the view switch. What lies
    /// between in the guide steps aside until focus moves on, so Down returns
    /// to the same channel.
    @State private var returnsToList = false

    /// What changes with each step of focus. It is not state of the page, whose
    /// body would run for every step then: only the hero reads it in its own.
    @MainActor
    @Observable
    final class Following {
        /// The block the hero describes: the one focus was on last.
        var heroBlock: String?
        /// The block whose picture the panel shows. It follows `heroBlock` once
        /// focus has rested, so a held arrow starts no picture per step.
        var heroPicture: String?
        /// What the server said about each program read so far, empty for one with
        /// no description. The lists leave descriptions out.
        var descriptions: [String: String] = [:]
        /// The channel in the station column that has focus.
        var channel: String?
        /// Only a destination inside the listing can be its entry point. In
        /// particular, returning Down from Search must not select Search again.
        /// `store.tvPlace` keeps the same place as a channel and a time.
        fileprivate var lastFocus: Focus?
    }

    private var heroBlock: String? {
        get { following.heroBlock }
        nonmutating set { if following.heroBlock != newValue { following.heroBlock = newValue } }
    }
    private var lastListingFocus: Focus? {
        get { following.lastFocus }
        nonmutating set {
            guard following.lastFocus != newValue else { return }
            following.lastFocus = newValue
            gridFocus.entry = newValue?.gridTarget
        }
    }

    private var playerEntry: TVLiveTVListingEntry {
        TVLiveTVListingEntry(channelID: store.stream.channel?.id ?? store.returnChannelID, previousID: lastChannel)
    }

    /// Where the viewer was, for a return from the menu or another tab.
    private var place: TVLiveTVListingEntry {
        var place = store.tvPlace ?? .first
        if place.hasCome(by: store.serverNow) { place.time = nil }
        return place
    }

    /// Back from the player: the channel playing, at the time the viewer
    /// opened it from.
    private var returnEntry: TVLiveTVListingEntry {
        let entry = playerEntry
        return entry.channelID != nil && entry.channelID == place.previousID ? place : entry
    }

    /// Where a view is entered: from the menu or another tab, or from the
    /// player with its Guide button.
    private var listingEntry: TVLiveTVListingEntry {
        store.tvPlace == nil || store.stream.presentation == .guide ? playerEntry : place
    }

    private var activeEntry: TVLiveTVListingEntry? {
        guard scenePhase == .active, !isTopMenuFocused, !showingPanel, !store.stream.expanded else { return nil }
        return pendingEntry
    }

    /// The grid is one control of the page here.
    @FocusState private var focus: Focus?
    @State private var gridFocus = TVLiveTVGridFocus()
    /// What has focus, down to the cell of the grid.
    private var focused: Focus? {
        if let target = gridFocus.target { return .grid(target) }
        return focus == .grid(nil) ? nil : focus
    }
    @FocusState private var dockFocus: LiveTVDock.Target?

    private struct Scope: Equatable {
        let filter: LiveTVStore.Filter
        let group: String?
    }

    fileprivate enum Focus: Hashable {
        case card(String)
        case view(LiveTVGuideViewChoice)
        case filter(LiveTVStore.Filter)
        case earlier, now, later, collections, search, scope, clear, retry
        /// A cell of the grid, or the grid wherever focus enters it.
        case grid(TVLiveTVGuideGrid.Target?)

        var gridTarget: TVLiveTVGuideGrid.Target? {
            if case .grid(let target) = self { target } else { nil }
        }
    }

    private static let gridTop = "gridTop"
    private static let rulerHeight: CGFloat = 44

    private var format: LiveTVFormat { store.format(locale: locale) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.siloBackground.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 12) {
                        Group {
                            if !store.usesLiveGuide {
                                controlBar
                            } else {
                                liveControls
                            }
                        }
                        .disabled(holdsUp)
                        if shownView == .fullGuide {
                            hero
                        } else {
                            onNowContent
                        }
                    }
                    // The small player is the last control of the row: Right
                    // from the others, and Up leaves the page from it too.
                    if let playing = store.stream.channel {
                        OwnBody { smallPlayer(playing) }
                    }
                }
                // A press releases as four columns become three. Keep that press
                // animation from carrying the focused card across its neighbours.
                .transaction(value: store.stream.channel != nil) { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }
                if shownView == .fullGuide {
                    content
                }
            }
            .padding(.top, SiloTheme.Skyline.barTopInset + SiloTheme.Skyline.barHeight + 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(TVLiveTVActionFailure(store: store))
        .onExitCommand(perform: guideExit)
        .modifier(LiveTVStreamPresentation(store: store, presentingDetails: selection != nil || showsCollections || showingPanel) {
            // Full Guide asks for what is on now.
            let entry = store.stream.presentation == .guide ? playerEntry : returnEntry
            store.resumeTVListing(shownView, at: entry.opensAt)
            pendingEntry = entry
        })
        .preference(key: TVPagePanelOpenKey.self, value: showingPanel || selection != nil || showsCollections || holdsUp)
        // Hit testing alone does not prevent tvOS from repairing focus
        // to Now or a program while the tab hands focus to its menu.
        .disabled(isBehindMenu || store.tvPanel == .filters || showsTimeChoices)
        .overlay {
            if showsTimeChoices {
                ZStack {
                    Color.black.opacity(0.58).ignoresSafeArea()
                    TVLiveTVTimeChoices(store: store) {
                        showsTimeChoices = false
                        focus = .now
                    }
                }
            } else if store.tvPanel == .filters {
                ZStack {
                    Color.black.opacity(0.58).ignoresSafeArea()
                    LiveTVFilters(store: store, close: closePanel, manageCollections: {
                        store.tvPanel = nil
                        showsCollections = true
                    })
                }
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { store.tvPanel == .search },
            set: { if !$0 { store.tvPanel = nil } }
        ), onDismiss: {
            if let channel = searchSelection {
                searchSelection = nil
                panelOrigin = nil
                watch(channel)
            } else if let entry = searchEntry {
                searchEntry = nil
                panelOrigin = nil
                pendingEntry = entry
            } else {
                restoreListingFocus()
            }
        }) {
            NavigationStack {
                TVLiveTVSearch(store: store) { choice, everywhere in
                    switch choice {
                    case .list(let query):
                        if everywhere { store.setFilter(.all) }
                        store.search(query)
                    case .watch(let channel):
                        // The guide keeps the channels it had.
                        searchSelection = channel
                    case .program(let channel, let start):
                        heroBlock = nil
                        lastListingFocus = nil
                        searchEntry = store.showTVProgram(on: channel.id, at: start, everywhere: everywhere)
                    }
                    store.tvPanel = nil
                }
            }
        }
        .onAppear { store.activate() }
        .task {
            // A player or detail cover can hide the page. Returning keeps
            // the same scroll position, lineup and guide window.
            guard !didOpen else { return }
            didOpen = true
            store.backdropWidth = 640
            store.resumeTVListing(shownView, at: listingEntry.opensAt)
            await store.openLineup()
        }
        .task(id: store.homeRequestID) {
            if store.openHomeDestination(using: router) { pendingEntry = playerEntry }
        }
        .onChange(of: shownView) { _, next in
            heroBlock = nil
            lastListingFocus = nil
            store.resumeTVListing(next, at: listingEntry.opensAt)
        }
        .onChange(of: store.fullGuideRequests) { _, _ in
            heroBlock = nil
            pendingEntry = playerEntry
        }
        .onChange(of: isTopMenuFocused) { _, owns in
            if owns { pendingEntry = nil }
        }
        .onDisappear { store.deactivate() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                // The picture goes, and the cards start over without it. What
                // is open over the page brings focus back by itself.
                let isCovered = showingPanel || showsCollections || selection != nil
                let inCards = shownView == .onNow && !isCovered && !isTopMenuFocused && (focus == nil || isInListing)
                if store.stream.channel != nil, dockFocus != nil || inCards { pendingEntry = listingEntry }
                store.stream.stop()
            }
            if phase == .active { store.cameToFront() }
        }
        // The small player is gone: closed here or stopped from another
        // device. Go on from where the viewer was, also in the cards, which
        // start over in four columns.
        .onChange(of: store.stream.channel == nil) { _, isGone in
            guard isGone, !store.stream.coverPresented,
                  dockFocus != nil || (shownView == .onNow && isInListing) else { return }
            restoreListingFocus()
        }
        .onChange(of: store.guide, initial: true) { _, guide in
            refreshOnNow()
            if let guide { followSchedule(guide) }
        }
        .onChange(of: store.onNow) { _, page in
            if let page { followCards(page) }
        }
        // One page can be too short for a quick viewer, and a read of the
        // rows below keeps one for the rows above from going out.
        .onChange(of: store.loadingMore) { _, _ in
            if !focusIsElsewhere, pendingEntry == nil { loadEarlierRows(before: lastListingFocus, retry: false) }
        }
        // Now, Earlier and Later show the start of their window, wherever
        // focus had scrolled the grid to in time.
        .onChange(of: store.nowRequests) { _, _ in
            gridFocus.scrollToStart()
            if store.stream.channel != nil { heroBlock = nil }
        }
        .onChange(of: store.guide?.start) { _, _ in gridFocus.scrollToStart() }
        .onReceive(clock) { _ in refreshOnNow() }
        .onAppear { applyFocusRequest(focusRequest) }
        .onChange(of: focusRequest) { _, request in applyFocusRequest(request) }
        .onChange(of: focus) { _, _ in focusMoved() }
        // One remote handler for the guide. While a channel plays, Play/Pause
        // goes back to it from anywhere on the page, as its dock shows, and a
        // held Select has the details. Otherwise it opens the details.
        .onPlayPauseCommand {
            guard !store.stream.expanded, !store.stream.coverPresented, !showingPanel else { return }
            if store.stream.channel != nil {
                store.stream.expanded = true
                return
            }
            switch focused {
            case .grid(.block(let id)):
                guard let found = block(id) else { return }
                selection = LiveTVProgramSelection(channel: found.channel, block: found.block)
            case .grid(.channel(let id)):
                guard let row = store.guide?.row(for: id), let current = store.nowAndNext(for: id).now else { return }
                selection = LiveTVProgramSelection(channel: row.channel, block: current)
            case .card(let channelId):
                guard let item = store.onNow?.item(for: channelId),
                      let block = LiveTVOnNowCard(item).block else { return }
                selection = LiveTVProgramSelection(channel: item.channel, block: block)
            default:
                return
            }
        }
        .fullScreenCover(item: $selection, onDismiss: {
            if let afterDetails { afterDetails() } else { restoreListingFocus() }
            afterDetails = nil
        }) { selection in
            TVLiveTVProgramDetail(
                selection: selection,
                store: store,
                onWatch: { channel in
                    afterDetails = { watch(channel) }
                    self.selection = nil
                },
                onOpenInLibrary: { contentId in
                    afterDetails = { router.navigate(to: .itemDetail(contentId: contentId)) }
                    self.selection = nil
                }
            )
        }
        .fullScreenCover(isPresented: $showsCollections, onDismiss: restoreListingFocus) {
            TVLiveTVCollectionsView(store: store)
        }
    }

    /// Focus went to another control of the page or of the grid. On its way out
    /// of the grid it is nowhere for a moment, which is not a move.
    private func focusMoved() {
        let channel: String? = if case .channel(let id) = gridFocus.target { id } else { nil }
        if following.channel != channel { following.channel = channel }
        guard let next = focused else { return }
        // On the way out of the grid it can still say where focus was.
        if dockFocus == nil, returnsToList {
            if case .view = next {} else { returnsToList = false }
        }
        if case .grid(.block(let id)) = next, let item = block(id) {
            // A return brings its own time.
            let from = if let pendingEntry { pendingEntry.time.map(TVLiveTVTimeFocus.init(time:)) } else { gridFocus.time }
            gridFocus.time = TVLiveTVTimeFocus(block: item.block, previous: from, now: store.serverNow)
            heroBlock = id
        } else {
            gridFocus.time = nil
        }
        if let channel { heroBlock = onNow[channel] }
        guard !showingPanel, !store.stream.expanded, pendingEntry == nil else { return }
        notePlace(next)
        loadEarlierRows(before: next)
    }

    /// The "on now" marks change when a program boundary passes, not on
    /// every tick of the clock.
    private func refreshOnNow() {
        let next = store.guide?.onNowBlockIds(at: store.serverNow) ?? [:]
        if next != onNow { onNow = next }
    }

    private var shownView: LiveTVGuideViewChoice { store.tvGuideView }

    /// Back goes from the list to the small player while a channel plays, and
    /// then to the view switch. In a long lineup the arrows take too long to
    /// reach them. The shell takes Back from the switch to the top bar.
    /// Presented panels handle their own.
    private var guideExit: (() -> Void)? {
        guard !showingPanel, !isBehindMenu, !isTopMenuFocused,
              !store.stream.expanded, !store.stream.coverPresented,
              selection == nil, !showsCollections else { return nil }
        if store.stream.presentation == .guide {
            return { store.stream.expanded = true }
        }
        // The switch is disabled while rows above the list are read.
        guard isBelowControls, !holdsUp else { return nil }
        if isInListing, store.stream.channel != nil {
            return {
                pendingEntry = nil
                returnsToList = true
                dockFocus = .expand
            }
        }
        return {
            pendingEntry = nil
            returnsToList = isInListing || returnsToList
            focus = .view(shownView)
        }
    }

    private var isInListing: Bool {
        // The page does not hear of each step in the grid, only of the way in and out.
        if gridFocus.isInside { return true }
        return switch focus {
        case .card, .grid: true
        default: false
        }
    }

    private var isBelowControls: Bool {
        isInListing || dockFocus != nil || (picksTimeAtRuler && focus == .now)
    }

    /// Guide or On Now, first in the controls so that it stays in place
    /// from one view to the other. A choice enters the list at the viewer's
    /// channel, and so does choosing the view already on screen.
    private var viewSwitch: some View {
        HStack(spacing: 4) {
            ForEach([LiveTVGuideViewChoice.fullGuide, .onNow], id: \.self) { choice in
                pill(AppLanguage.string(choice.tvTitle, locale: locale), focus: .view(choice),
                     selected: choice == shownView, icon: choice.tvSymbol) {
                    store.selectTVView(choice)
                    pendingEntry = listingEntry
                }
            }
        }
        .background(Capsule().fill(Color.white.opacity(0.08)))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.tvViewLabel))
    }

    /// The program the viewer was on can leave the schedule, or end while the
    /// window moves on. Stay on its channel and time. A reload never takes
    /// focus from the docked player, a control or a panel: they only find the
    /// new place on the next move into the listing.
    private func followSchedule(_ guide: LiveTVGuideWindow) {
        if case .grid(.channel(let id)) = lastListingFocus, guide.row(for: id) == nil, pendingEntry == nil,
           let index = place.destination(in: guide.rows, from: guide.startOffset) {
            // Favorites loses a channel with its mark. The next one took its place.
            if focusIsElsewhere { lastListingFocus = .grid(.channel(guide.rows[index].id)) } else { pendingEntry = place }
            return
        }
        guard case .grid(.block(let id)) = lastListingFocus, !guide.rows.isEmpty, block(id) == nil, pendingEntry == nil else { return }
        if !focusIsElsewhere {
            pendingEntry = place
        } else if let index = place.destination(in: guide.rows, from: guide.startOffset),
                  let target = entryBlock(in: guide.rows[index].gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram),
                                          at: entryTime(place.time, in: guide)) {
            lastListingFocus = .grid(.block(target.id))
        }
    }

    /// The same for a card, which leaves Favorites with its mark. The one that
    /// took its place is next.
    private func followCards(_ page: LiveTVOnNow) {
        guard case .card(let id) = lastListingFocus, page.item(for: id) == nil, pendingEntry == nil,
              let index = place.destination(in: page.items, from: page.startOffset) else { return }
        if focusIsElsewhere { lastListingFocus = .card(page.items[index].id) } else { pendingEntry = place }
    }

    private var focusIsElsewhere: Bool {
        dockFocus != nil || isTopMenuFocused || isBehindMenu || showingPanel || store.stream.expanded
            || selection != nil || showsCollections || (focused != nil && focused != lastListingFocus)
    }

    private func loadEarlierRows(before next: Focus?, retry: Bool = true) {
        store.loadEarlierRows(shownView, focusedAt: listingIndex(of: next), columns: columns, retry: retry)
    }

    private func listingIndex(of place: Focus?) -> Int? {
        switch place {
        case .card(let id): store.onNow?.items.firstIndex { $0.id == id }
        case .grid(let target?): store.guide?.rows.firstIndex { $0.id == target.channelID }
        default: nil
        }
    }

    /// A held Up must not end in the controls or the top bar only because the
    /// rows above are still being read. Back still leads to the bar.
    private var holdsUp: Bool {
        store.holdsUp(shownView, focusedAt: listingIndex(of: lastListingFocus), columns: columns) && !focusIsElsewhere
    }

    private var columns: Int {
        guard shownView == .onNow else { return 1 }
        return store.stream.channel == nil ? 4 : 3
    }

    /// A player that closes can hand focus back to the card that opened it
    /// just after this claim. Ask until it holds. False when the entry is
    /// no longer wanted. `reveal` brings the target on screen for another try.
    private func claim(_ target: Focus, reveal: () -> Void = {}) async -> Bool {
        for attempt in 0..<5 {
            guard !Task.isCancelled, activeEntry != nil else { return false }
            if attempt > 0 { reveal() }
            lastListingFocus = target
            setFocus(target)
            try? await Task.sleep(for: .milliseconds(80))
            if focused == target { break }
        }
        return !Task.isCancelled && activeEntry != nil
    }

    /// The grid moves focus between its own cells. From outside, only the
    /// page can send focus there, and the grid takes it to its entry.
    private func setFocus(_ target: Focus) {
        guard let cell = target.gridTarget else { return focus = target }
        if gridFocus.isInside { gridFocus.move(to: cell) } else { focus = .grid(nil) }
    }

    /// Remembers what the viewer is looking at. The clock moves the guide
    /// only for a viewer who is at now.
    private func notePlace(_ next: Focus?) {
        switch next {
        case .card(let id):
            store.holdsGuideWindow = false
            store.tvPlace = TVLiveTVListingEntry(
                previousID: id, position: position(of: id, in: store.onNow?.items, from: store.onNow?.startOffset)
            )
        case .grid(.channel(let id)):
            let hidden = scroll.window.firstStep > 0
            store.holdsGuideWindow = hidden
            note(channel: id, time: hidden ? store.tvPlace?.time : nil)
        case .grid(.block(let id)):
            guard let item = block(id) else { return }
            let now = store.serverNow
            // A long program that is on can also hold the later time the
            // viewer came from.
            let isNow = (item.block.start..<item.block.end).contains(now) && (gridFocus.time?.time ?? now) <= now
            store.holdsGuideWindow = !isNow
            note(channel: item.channel.id, time: isNow ? nil : gridFocus.time?.time, onProgram: true)
        default:
            return
        }
        lastListingFocus = next
    }

    private func note(channel id: String, time: Date?, onProgram: Bool = false) {
        store.tvPlace = TVLiveTVListingEntry(
            previousID: id, time: time, position: position(of: id, in: store.guide?.rows, from: store.guide?.startOffset),
            wasAhead: time.map { $0 > store.serverNow } ?? false, onProgram: onProgram
        )
    }

    private func position<Item: Identifiable>(of id: String, in items: [Item]?, from start: Int?) -> Int
    where Item.ID == String {
        (start ?? 0) + (items?.firstIndex { $0.id == id } ?? 0)
    }

    private func applyFocusRequest(_ request: Int) {
        guard request > 0, request != lastAppliedFocusRequest else { return }
        lastAppliedFocusRequest = request
        guard !isTopMenuFocused, !showingPanel else { return }
        pendingEntry = listingEntry
    }

    private var scope: Scope { Scope(filter: store.filter, group: store.listing.group) }

    /// Back returns to the button. A new choice opens its first channel.
    private func closePanel() {
        store.tvPanel = nil
        if let panelScope, panelScope != scope {
            panelOrigin = nil
            pendingEntry = .first
        } else {
            restoreListingFocus()
        }
        panelScope = nil
    }

    /// A changed lineup can remove the old target. Only start at the top
    /// when the previous card, channel or program is no longer available.
    private func restoreListingFocus() {
        if let origin = panelOrigin {
            panelOrigin = nil
            setFocus(origin)
            return
        }
        switch lastListingFocus {
        case .grid(.block(let id)) where block(id) != nil:
            setFocus(.grid(.block(id)))
        case .grid(.channel(let id)) where store.guide?.row(for: id) != nil:
            setFocus(.grid(.channel(id)))
        default:
            pendingEntry = place
        }
    }

    /// One button for the time, at the start of the ruler. Earlier, Now and
    /// Later do not fit in the row of controls beside the small player.
    private var picksTimeAtRuler: Bool { store.usesLiveGuide || store.stream.channel != nil }

    /// The small player brings its own space at the end of the row.
    private var trailingPadding: CGFloat { store.stream.channel == nil ? SiloTheme.safePadding : 0 }

    private var timePicker: some View {
        pill(windowLabel, focus: .now, selected: !store.followsNow, icon: "clock") {
            showsTimeChoices = true
        }
        .frame(maxWidth: TVLiveTVGuideGrid.channelColumnWidth - 12, alignment: .leading)
    }

    private var windowLabel: String {
        let now = AppLanguage.string(.tvGuideNow, locale: locale)
        guard let window = store.windowStart else { return now }
        let start = window.addingTimeInterval(Double(scroll.window.firstStep) * LiveTVGuideLoader.step)
        if store.followsNow && start <= store.serverNow { return now }
        if LiveTVTimeZone.isSameDay(start, store.serverNow, in: format.zone) { return format.time(start) }
        return "\(format.shortDay(start)) \(format.time(start))"
    }

    private var liveControls: some View {
        HStack(spacing: 18) {
            viewSwitch
            if filtered {
                pill(AppLanguage.string(store.tvClearLabel, locale: locale), focus: .clear, selected: false, icon: "xmark") {
                    store.tvPanel = nil
                    store.clearTVSearchOrFilters()
                    pendingEntry = .first
                }
            }
            pill(store.scopeName(locale: locale), focus: .scope, selected: store.filter != .all || store.listing.group != nil,
                 icon: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease") {
                panelOrigin = .scope
                panelScope = scope
                withAnimation(.easeOut(duration: 0.18)) { store.tvPanel = .filters }
            }
            .accessibilityHint(Text(.tvGuideFilterLabel))
            let query = store.listing.search
            pill(query.isEmpty ? AppLanguage.string(.searchTitle, locale: locale) : query,
                 focus: .search, selected: !query.isEmpty, icon: "magnifyingglass") {
                panelOrigin = .search
                store.tvPanel = .search
            }
            .accessibilityLabel(Text(.searchTitle))
            .accessibilityValue(Text(verbatim: query))
            Spacer(minLength: 0)
        }
        .padding(.leading, SiloTheme.safePadding)
        .padding(.trailing, trailingPadding)
        .padding(.vertical, 4)
        .focusSection()
        .defaultFocus($focus, dockFocus == nil ? .view(shownView) : .search, priority: .userInitiated)
        .onMoveCommand { direction in
            if direction == .up { onTopMenuFocusRequest() }
        }
    }

    // MARK: Filters and window

    private var controlBar: some View {
        HStack(spacing: 14) {
            viewSwitch
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    pill(AppLanguage.string(.tvGuideAll, locale: locale), focus: .filter(.all), selected: store.filter == .all && store.listing.group == nil) {
                        store.setFilter(.all)
                    }
                    pill(
                        AppLanguage.string(.tvGuideFavorites, locale: locale),
                        focus: .filter(.favorites), selected: store.filter == .favorites, icon: "star.fill"
                    ) {
                        store.setFilter(.favorites)
                    }
                    ForEach(store.collections) { collection in
                        pill(
                            collection.name, focus: .filter(.collection(collection.id)),
                            selected: store.filter == .collection(collection.id)
                        ) {
                            store.setFilter(.collection(collection.id))
                        }
                    }
                }
                // Room for the focused filter to grow. The strip is clipped:
                // a filter must not show through the next button.
                .padding(.vertical, 10)
                .padding(.horizontal, 6)
            }
            Spacer(minLength: 20)
            HStack(spacing: 12) {
                if shownView == .fullGuide, !picksTimeAtRuler {
                    pill(AppLanguage.string(.tvGuideEarlier, locale: locale), focus: .earlier, selected: false) {
                        store.shiftWindow(by: -LiveTVGuideLoader.shift)
                    }
                    .disabled(!store.canShiftEarlier)
                    pill(AppLanguage.string(.tvGuideNow, locale: locale), focus: .now, selected: false) {
                        store.showNow()
                    }
                    pill(AppLanguage.string(.tvGuideLater, locale: locale), focus: .later, selected: false) {
                        store.shiftWindow(by: LiveTVGuideLoader.shift)
                    }
                    .disabled(!store.canShiftLater)
                }
                pill(AppLanguage.string(.tvCollectionsTitle, locale: locale), focus: .collections, selected: false) {
                    showsCollections = true
                }
            }
        }
        .padding(.leading, SiloTheme.safePadding)
        .padding(.trailing, trailingPadding)
        .focusSection()
        // Coming up from the grid lands on the active filter, not on
        // whichever pill is nearest. The small player is beside the last one.
        .defaultFocus($focus, dockFocus == nil ? .filter(store.filter) : .collections, priority: .userInitiated)
        .onMoveCommand { direction in
            if direction == .up { onTopMenuFocusRequest() }
        }
    }

    private func pill(_ title: String, focus target: Focus, selected: Bool, icon: String? = nil, action: @escaping () -> Void) -> some View {
        let isFocused = focus == target
        return Button(action: action) {
            HStack(spacing: 10) {
                if let icon { Image(systemName: icon) }
                Text(verbatim: title).minimumScaleFactor(0.78)
                if target == .scope || (target == .now && picksTimeAtRuler) {
                    Image(systemName: "chevron.down").font(.system(size: 18, weight: .bold))
                }
            }
            .font(.system(size: 26, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(isFocused ? Color.black : Color.white.opacity(selected ? 1 : 0.75))
            .padding(.horizontal, 26)
            .frame(height: target == .now && picksTimeAtRuler ? 42 : 56)
            .background(
                Capsule().fill(isFocused ? Color.white : Color.white.opacity(selected ? 0.22 : 0.08))
            )
            .scaleEffect(isFocused ? 1.05 : 1)
        }
        .buttonStyle(.siloFlat)
        .focused($focus, equals: target)
        .animation(SiloTheme.springAnimation, value: isFocused)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Hero

    private typealias Program = (channel: LiveTVChannel, block: LiveTVGuideBlock, next: LiveTVGuideBlock?)

    /// Keep the player's title in place while the schedule loads and focus
    /// moves to the tuned channel, including channels on later pages.
    private var heroProgram: Program? {
        if let id = following.channel, let row = store.guide?.row(for: id) {
            let shows = store.nowAndNext(for: id)
            guard let current = shows.now else { return nil }
            return (row.channel, current, shows.next)
        }
        if dockFocus == nil, pendingEntry?.channelID == nil, let id = heroBlock, let focused = block(id) { return focused }
        if let channel = store.stream.channel {
            let shows = store.nowAndNext(for: channel.id)
            if let current = shows.now { return (channel, current, shows.next) }
        }
        guard let guide = store.guide,
              let index = listingEntry.destination(in: guide.rows, from: guide.startOffset) else { return nil }
        let row = guide.rows[index]
        let current = store.followsNow ? onNow[row.id] : nil
        return (current ?? row.blocks.first?.id).flatMap(block)
    }

    /// A blank line holds the place of a description that is still being read,
    /// so that what comes up next does not move up into it and back down.
    private static let pendingDescription = " "

    private func heroDescription(of found: Program) -> String? {
        guard found.channel.isLive, let id = found.block.detailProgram?.id else { return nil }
        return following.descriptions[id] ?? Self.pendingDescription
    }

    private func previewDescription(of card: LiveTVOnNowCard) -> String? {
        guard card.channel.isLive, let id = card.block?.program?.id else { return nil }
        return following.descriptions[id] ?? Self.pendingDescription
    }

    private func readDescription(of id: String) async {
        guard following.descriptions[id] == nil, let details = try? await store.program(id) else { return }
        following.descriptions[id] = details.description?.liveTVNonblank ?? ""
    }

    /// In a body of its own, over room the page gives it whatever it says.
    private var hero: some View {
        Color.clear
            .frame(height: heroHeight)
            .overlay(alignment: .topLeading) { OwnBody { heroContent } }
            .padding(.leading, SiloTheme.safePadding)
            .padding(.trailing, trailingPadding)
    }

    /// Runs again for what `content` reads of an observable, and the page
    /// around it does not.
    private struct OwnBody<Content: View>: View {
        @ViewBuilder let content: () -> Content

        var body: some View { content() }
    }

    private var heroContent: some View {
        let now = store.serverNow
        let found = heroProgram
        let summary = found?.block.detailProgram?.mediaItemId.flatMap { store.guide?.summaries[$0] }
        let picture = summary?.backdropUrl ?? found?.block.detailProgram?.imageUrl
        let undescribed = found.flatMap {
            $0.channel.isLive && summary?.overview?.liveTVNonblank == nil ? $0.block.detailProgram?.id : nil
        }
        return HStack(alignment: .top, spacing: 40) {
            VStack(alignment: .leading, spacing: 4) {
                if let found {
                    HStack(spacing: 14) {
                        if found.block.hasListing, found.block.start <= now, found.block.end > now {
                            Text(.tvGuideOnNow)
                                .font(.system(size: 20, weight: .bold))
                                .textCase(.uppercase)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.red))
                        }
                        LiveTVChannelTile(channel: found.channel, size: 40)
                        Text(verbatim: found.channel.displayName)
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.8))
                        if found.channel.isUnplayable {
                            Text(.tvLiveUnplayable)
                                .font(.system(size: 23, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.white.opacity(0.22)))
                        }
                        if found.block.hasListing {
                            Text(verbatim: found.block.whenLabel(format: format, now: now))
                                .font(.system(size: 24))
                                .foregroundStyle(Color.white.opacity(0.8))
                                .layoutPriority(1)
                        } else if let zone = format.zoneLabel(at: found.block.start) {
                            Text(.tvGuideZoneNamed(zone))
                                .font(.system(size: 24))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    Text(verbatim: found.block.gridTitle(locale: locale)
                        ?? AppLanguage.string(.tvGuideNothingScheduled, locale: locale))
                        .marked(found.block.detailProgram?.mark(at: now), orElse: .shortensTitle)
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(.white.opacity(found.block.isUnlisted ? 0.6 : 1))
                        .lineLimit(1)
                    if let card = found.block.tvCard(on: found.channel, summary: summary),
                       let facts = format.tvCardFacts(card, expanded: true) {
                        Text(verbatim: facts)
                            .font(.system(size: 24))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    let overview = summary?.overview?.liveTVNonblank ?? heroDescription(of: found)
                    if let overview, !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(.system(size: 23))
                            .foregroundStyle(Color.white.opacity(0.7))
                            .lineLimit(found.next == nil ? 2 : 1)
                    }
                    if !found.block.isUnlisted, let next = found.next, let title = next.gridTitle(locale: locale) {
                        Text(.tvOnNowNext(format.zonedTime(next.shownRange.start), AppLanguage.isolated(title)))
                            .font(.system(size: 22))
                            .foregroundStyle(Color.white.opacity(0.7))
                            .lineLimit(1)
                    } else if !found.block.hasListing, !found.channel.isLive,
                              found.block.start <= now, now < found.block.end {
                        Text(.tvPlayerNothingPlayingBody)
                            .font(.system(size: 23))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .lineLimit(2)
                    }
                } else {
                    Text(.tvTitle)
                        .font(.system(size: 44, weight: .bold))
                        .foregroundStyle(.white)
                    if let day = dayLabel {
                        Text(verbatim: day)
                            .font(.system(size: 26))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            if store.stream.channel == nil, let found {
                let rested = heroBlock == nil || following.heroPicture == heroBlock
                if store.usesLiveGuide || picture != nil {
                    artwork(channel: found.channel, url: rested ? picture : nil, thumbhash: summary?.backdropThumbhash,
                            height: heroHeight)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: heroBlock) {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            following.heroPicture = heroBlock
        }
        .task(id: undescribed) {
            // A held arrow asks for nothing on its way.
            guard let undescribed else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            await readDescription(of: undescribed)
        }
    }

    private var heroHeight: CGFloat { 196 }

    // MARK: Small player

    /// The playing channel belongs to the viewer, even when a search or filter
    /// leaves nothing to describe beside it. What the page says of a program
    /// follows focus, so the title of this one stays below the picture, clear
    /// of its subtitles.
    private func smallPlayer(_ playing: LiveTVChannel) -> some View {
        let large = shownView == .onNow
        return VStack(alignment: .leading, spacing: large ? 14 : 5) {
            LiveTVDock(store: store, large: large, focus: $dockFocus)
            if large, let item = store.currentItem(for: playing.id, at: store.serverNow) {
                preview(LiveTVOnNowCard(item))
            } else {
                LiveTVNow(store: store) { _ in
                    if let title = store.nowAndNext(for: playing.id).now?.gridTitle(locale: locale) {
                        Text(verbatim: title)
                            .font(large ? .headline : .system(size: 23, weight: .semibold))
                            .lineLimit(large ? 2 : 1)
                            .frame(width: large ? nil : 304, height: large ? nil : 28, alignment: .leading)
                    }
                }
            }
        }
        .frame(width: large ? 600 : nil, alignment: .leading)
        .frame(maxHeight: large ? .infinity : nil, alignment: .top)
        .padding(.top, 4)
        .padding(.leading, large ? 32 : 40)
        .padding(.trailing, SiloTheme.safePadding)
        .disabled(holdsUp)
        .focusSection()
        .defaultFocus($dockFocus, .expand, priority: .userInitiated)
        .onMoveCommand { direction in
            if direction == .up { onTopMenuFocusRequest() }
        }
    }

    private var dayLabel: String? {
        guard let start = store.windowStart else { return nil }
        let inside = start.addingTimeInterval(LiveTVGuideLoader.step)
        guard !LiveTVTimeZone.isSameDay(inside, store.serverNow, in: store.displayTimeZone) else { return nil }
        return format.day(inside)
    }

    // MARK: On Now

    private var onNowContent: some View {
        channelResults
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, SiloTheme.safePadding)
            .padding(.trailing, trailingPadding)
    }

    @ViewBuilder
    private var channelResults: some View {
        if let page = store.onNow, !page.items.isEmpty {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 22, alignment: .top), count: self.columns)
            // Rows that are not where the viewer goes are being replaced.
            let target = store.onNowLoad == .loading ? nil : activeEntry?.destination(in: page.items, from: page.startOffset)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    LiveTVNow(store: store) { now in
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(page.items) { item in
                                ChannelCard(item: item, now: now, store: store, focus: $focus,
                                            selection: $selection, watch: watch)
                                    .equatable()
                                    .onAppear {
                                        store.noteOnNowCard(item.id, visible: true)
                                        if page.hasMoreChannels, page.items.suffix(12).contains(where: { $0.id == item.id }) {
                                            store.loadMore(.onNow)
                                        }
                                    }
                                    .onDisappear { store.noteOnNowCard(item.id, visible: false) }
                            }
                            if page.hasMoreChannels {
                                LiveTVPageEnd(store: store, view: .onNow, count: page.items.count)
                            }
                        }
                        // Cards that move to other columns can stop telling
                        // the page about their focus. Start with new ones.
                        .id(columns.count)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        // A taller grid needs space to lift its last row
                        // above the TV safe area when a dock opens. Keep
                        // two rows in place when the whole lineup fits.
                        .padding(.bottom, page.items.count > columns.count * 2 ? SiloTheme.safePadding : 12)
                        .id(Self.gridTop)
                    }
                }
                .clipped()
                .task(id: target) {
                    guard let index = target else { return }
                    let id = page.items[index].id
                    // The first two rows show from the top, with the focus
                    // ring inside the padding. Aim at the whole grid: a card's
                    // own edge also moves the grid sideways by its padding.
                    func reveal() {
                        if index < columns.count * 2 {
                            proxy.scrollTo(Self.gridTop, anchor: .top)
                        } else {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                    reveal()
                    await Task.yield()
                    // Focus can only reach a card that is loaded, and tvOS 26 can
                    // drop a scroll away from the card that has it. A card that is
                    // there stays where it is.
                    guard await claim(.card(id), reveal: { if !store.hasOnNowCard(id) { reveal() } }) else { return }
                    pendingEntry = nil
                    notePlace(.card(id))
                    loadEarlierRows(before: .card(id))
                }
            }
            .focusSection()
            .modifier(CardEntry(following: following, focus: $focus))
            .opacity(store.onNowLoad == .loading ? 0.6 : 1)
        } else {
            placeholder {
                if !LiveTVFeatureStore.shared.isEnabled, LiveTVFeatureStore.shared.isResolved {
                    EmptyStateView(
                        icon: "tv",
                        title: AppLanguage.string(.tvUnavailableTitle, locale: locale),
                        subtitle: AppLanguage.string(.tvUnavailableBody, locale: locale)
                    )
                } else if store.onNowLoad == .failed {
                    EmptyStateView(icon: "exclamationmark.triangle", title: AppLanguage.string(.tvOnNowLoadFailed, locale: locale))
                } else if store.onNow == nil {
                    ProgressView { Text(.tvOnNowLoading) }
                } else {
                    emptyLineup
                }
            }
        }
    }

    /// Focus enters the cards where it was last. A modifier, so that the page's
    /// body does not run each time that changes.
    private struct CardEntry: ViewModifier {
        let following: Following
        let focus: FocusState<Focus?>.Binding

        func body(content: Content) -> some View {
            content.defaultFocus(focus, following.lastFocus, priority: .userInitiated)
        }
    }

    private func preview(_ card: LiveTVOnNowCard) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text(verbatim: card.channel.displayName).fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                if let start = card.start, let end = card.end {
                    Text(verbatim: format.zonedTimeRange(start, end)).monospacedDigit().fixedSize()
                }
            }
            .font(.system(size: 25))
            .foregroundStyle(.secondary)
            if card.isUnlisted {
                Text(.tvGuideNoListings).font(.system(size: 46, weight: .bold)).opacity(0.6)
            } else if let heading = card.heading, heading != card.channel.name {
                LiveTVNow(store: store) { now in
                    Text(verbatim: heading).font(.system(size: 46, weight: .bold)).marked(card.mark(at: now)).lineLimit(2)
                }
            }
            LiveTVNow(store: store) { now in
                if let fraction = card.progress(at: now) {
                    LiveTVElapsed(fraction: fraction, tint: card.channel.liveTint, thickness: 6)
                }
            }
            if let facts = format.tvCardFacts(card, expanded: true) {
                Text(verbatim: facts).font(.system(size: 24, weight: .medium)).lineLimit(1)
            }
            if let overview = card.overview ?? previewDescription(of: card), !overview.isEmpty {
                Text(verbatim: overview).font(.system(size: 25)).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
            if let next = card.upNext, next.title != card.channel.name {
                Text(.tvOnNowNext(format.zonedTime(next.start), AppLanguage.isolated(next.title)))
                    .font(.system(size: 25, weight: .medium)).lineLimit(1)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .task(id: card.overview == nil ? card.block?.program?.id : nil) {
            guard card.channel.isLive, card.overview == nil, let id = card.block?.program?.id else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await readDescription(of: id)
        }
    }

    private func artwork(channel: LiveTVChannel, url: String?, thumbhash: String?, height: CGFloat) -> some View {
        let color = channel.tileColor ?? .slate
        return ZStack {
            if let url, !url.isEmpty {
                LiveTVProgramArtwork(url: url, thumbhash: thumbhash, targetWidth: height * 16 / 9)
            } else {
                LinearGradient(colors: [color.fill.opacity(0.72), color.fill.opacity(0.12)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "wave.3.right")
                    .font(.system(size: height * 1.3, weight: .bold))
                    .foregroundStyle(color.accent)
                    .opacity(0.12)
                    .offset(x: height * 0.5)
                LiveTVChannelTile(channel: channel, size: height * 0.46)
                    .shadow(color: .black.opacity(0.3), radius: 30, y: 15)
            }
        }
        .frame(width: height * 16 / 9, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityHidden(true)
    }

    /// One channel's card. Select watches the channel; Play/Pause and a long
    /// press lead to the program's details and the channel's favorite mark.
    private struct ChannelCard: View, Equatable {
        let item: LiveTVOnNowItem
        let now: Date
        let store: LiveTVStore
        let focus: FocusState<Focus?>.Binding
        @Binding var selection: LiveTVProgramSelection?
        let watch: (LiveTVChannel) -> Void
        @Environment(\.locale) private var locale

        // The grid owns the bindings for its entire lifetime. A focus
        // move changes only the two faces whose native focus changed.
        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.store === rhs.store && lhs.item == rhs.item &&
                Int(lhs.now.timeIntervalSince1970 / 30) == Int(rhs.now.timeIntervalSince1970 / 30)
        }

        var body: some View {
            let format = store.format(locale: locale)
            let card = LiveTVOnNowCard(item)
            return Button {
                watch(card.channel)
            } label: {
                TVLiveTVCardFace(card: card, format: format, now: now, playing: store.stream.channel?.id == card.id)
            }
            .buttonStyle(.siloFlat)
            .focused(focus, equals: .card(card.id))
            .contextMenu {
                Button {
                    watch(card.channel)
                } label: {
                    Label(AppLanguage.string(.tvMenuWatch, locale: locale),
                          systemImage: card.state == .nothingOn ? "clock" : "play.fill")
                }
                if let block = card.block {
                    Button {
                        selection = LiveTVProgramSelection(channel: card.channel, block: block)
                    } label: {
                        Label(AppLanguage.string(.tvMenuDetails, locale: locale), systemImage: "info.circle")
                    }
                }
                Button {
                    Task { await store.setFavorite(channelId: card.channel.id, favorite: !card.channel.favorite) }
                } label: {
                    Label(
                        AppLanguage.string(card.channel.favorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite, locale: locale),
                        systemImage: card.channel.favorite ? "star.slash" : "star"
                    )
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Guide

    @ViewBuilder
    private var content: some View {
        if let guide = store.guide, !guide.rows.isEmpty {
            let destination = guideDestination(in: guide)
            VStack(spacing: 8) {
                // Keep both halves of the ruler out of the scrolling clip.
                HStack(spacing: 0) {
                    Group {
                        if picksTimeAtRuler { timePicker } else { Color.clear }
                    }
                    .frame(width: TVLiveTVGuideGrid.channelColumnWidth, height: Self.rulerHeight, alignment: .leading)
                    TVLiveTVGridRuler(scroll: scroll) {
                        ruler(guide)
                            .overlay(alignment: .bottomLeading) {
                                LiveTVNow(store: store) { now in nowLine(guide, at: now) }
                            }
                    }
                    .accessibilityHidden(true)
                }
                .focusSection()
                .disabled(holdsUp || returnsToList)
                LiveTVNow(store: store) { now in
                    TVLiveTVGuideGrid(
                        guide: guide, store: store, format: format, now: now, onNow: onNow, scroll: scroll, focus: gridFocus,
                        restingRow: guide.startOffset > 0
                            ? listingEntry.destination(in: guide.rows, from: guide.startOffset).map { guide.startOffset + $0 } : nil,
                        selection: $selection, watch: watch, onFocusMove: focusMoved
                    )
                }
                .focused($focus, equals: .grid(nil))
                // The lists go on to the edges of the screen, which is where the
                // focus system takes their middle from.
                .ignoresSafeArea(.container, edges: [.bottom, .trailing])
                .clipped()
                .task(id: destination) {
                    guard let destination else { return }
                    await Task.yield()
                    gridFocus.show(destination.target, row: destination.index, x: destination.x)
                    heroBlock = destination.blockID
                    guard await claim(.grid(destination.target)) else { return }
                    pendingEntry = nil
                    notePlace(.grid(destination.target))
                    loadEarlierRows(before: .grid(destination.target))
                }
            }
            .padding(.leading, SiloTheme.safePadding)
            .opacity(store.guideLoad == .loading ? 0.6 : 1)
        } else {
            placeholder { message }
        }
    }

    /// The page owns focus while loading. Keep a real action focused when a
    /// filter hides every channel so the viewer can clear it with Select.
    @ViewBuilder
    private func placeholder<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let message = content().frame(maxWidth: .infinity, maxHeight: .infinity)
        let failed = shownView == .onNow ? store.onNowLoad == .failed : store.guideLoad == .failed
        if failed && !LiveTVFeatureStore.shared.isKnownUnavailable {
            VStack(spacing: 32) {
                content().fixedSize(horizontal: false, vertical: true)
                Button(.commonRetry) {
                    if shownView == .onNow { store.showOnNow() } else { store.showGuide() }
                    pendingEntry = .first
                }
                .focused($focus, equals: .retry)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: pendingEntry) {
                if !showingPanel && !isTopMenuFocused { focus = .retry }
            }
        } else if store.usesLiveGuide && !filtered {
            message.tvPageFocusOwner(
                focusRequest: focusRequest, isTopMenuFocused: isTopMenuFocused || showingPanel,
                accessibilityLabel: AppLanguage.string(shownView.tvTitle, locale: locale),
                onMoveUp: onTopMenuFocusRequest
            )
        } else {
            message.task(id: pendingEntry) {
                guard !showingPanel, !isTopMenuFocused else { return }
                focus = store.usesLiveGuide ? (filtered ? .clear : .scope) : .filter(store.filter)
            }
        }
    }

    /// The guide has no rows to show. Its placeholder holds focus.
    @ViewBuilder
    private var message: some View {
        if !LiveTVFeatureStore.shared.isEnabled, LiveTVFeatureStore.shared.isResolved {
            EmptyStateView(
                icon: "tv",
                title: AppLanguage.string(.tvUnavailableTitle, locale: locale),
                subtitle: AppLanguage.string(.tvUnavailableBody, locale: locale)
            )
        } else if store.guideLoad == .failed {
            EmptyStateView(icon: "exclamationmark.triangle", title: AppLanguage.string(.tvGuideLoadFailed, locale: locale))
        } else if store.guide == nil {
            ProgressView { Text(.tvGuideLoading) }
        } else {
            emptyLineup
        }
    }

    /// The filter shows no channel.
    @ViewBuilder
    private var emptyLineup: some View {
        if store.usesLiveGuide && (!store.listing.search.isEmpty || store.listing.group != nil) {
            let query = store.listing.search
            let scope = store.scopeName(locale: locale)
            EmptyStateView(
                icon: "magnifyingglass",
                title: AppLanguage.string(store.emptySearchTitle, locale: locale),
                subtitle: query.isEmpty ? scope : "\(scope) · \(AppLanguage.isolated(query))"
            )
        } else {
            let text = store.filter.emptyText
            EmptyStateView(
                icon: text.icon, title: AppLanguage.string(text.title, locale: locale),
                subtitle: AppLanguage.string(text.body, locale: locale)
            )
        }
    }

    private func ruler(_ guide: LiveTVGuideWindow) -> some View {
        let step = LiveTVGuideLoader.step
        let count = Int((guide.end.timeIntervalSince(guide.start) / step).rounded(.up))
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let tick = guide.start.addingTimeInterval(Double(index) * step)
                Text(verbatim: format.rulerLabel(tick, in: guide))
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.75))
                    .lineLimit(1)
                    // A sliver such as "PM" at the station rail is ambiguous.
                    // The time button shows this partial slot in full.
                    .opacity(index < scroll.hiddenTicks ? 0 : 1)
                    .padding(.leading, LiveTVGridScroll.tickInset)
                    .frame(width: TVLiveTVGuideGrid.width(of: step), height: Self.rulerHeight, alignment: .leading)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1)
                    }
            }
        }
    }

    @ViewBuilder
    private func nowLine(_ guide: LiveTVGuideWindow, at now: Date) -> some View {
        if now >= guide.start, now < guide.end {
            Rectangle()
                .fill(Color.red)
                .frame(width: 30, height: 7)
                .clipShape(Capsule())
                .offset(x: TVLiveTVGuideGrid.width(of: now.timeIntervalSince(guide.start)) - 15)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private struct GuideDestination: Equatable {
        /// In the whole list.
        let index: Int
        let blockID: String
        /// The channel, or the program for a viewer who was among them.
        let target: TVLiveTVGuideGrid.Target
        /// Where the grid scrolls to show it, half an hour before its time.
        let x: CGFloat
    }

    private func guideDestination(in guide: LiveTVGuideWindow) -> GuideDestination? {
        // A failed refresh leaves the previous guide on screen and navigable.
        guard store.guideLoad != .loading,
              let index = activeEntry?.destination(in: guide.rows, from: guide.startOffset) else { return nil }
        let blocks = guide.rows[index].gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
        let time = entryTime(activeEntry?.time, in: guide)
        guard let program = entryBlock(in: blocks, at: time) else { return nil }
        let target: TVLiveTVGuideGrid.Target = if let activeEntry, activeEntry.onProgram || activeEntry.time != nil {
            .block(program.id)
        } else {
            .channel(guide.rows[index].id)
        }
        // The first two hours fit beside the station column.
        let ahead = time.timeIntervalSince(guide.start)
        let x = ahead < 4 * LiveTVGuideLoader.step ? 0 : TVLiveTVGuideGrid.width(of: ahead - LiveTVGuideLoader.step)
        return GuideDestination(index: guide.startOffset + index, blockID: program.id, target: target, x: x)
    }

    private func entryTime(_ wanted: Date?, in guide: LiveTVGuideWindow) -> Date {
        if let wanted, (guide.start..<guide.end).contains(wanted) { return wanted }
        return store.followsNow ? store.serverNow : guide.start
    }

    private func entryBlock(in blocks: [LiveTVGuideBlock], at time: Date) -> LiveTVGuideBlock? {
        blocks.first { $0.start <= time && time < $0.end } ?? blocks.first
    }

    // MARK: Actions

    private func row(containing id: String) -> LiveTVGuideChannelRow? {
        store.guide?.row(for: LiveTVGuideBlock.channelId(ofBlock: id))
    }

    private func block(_ id: String) -> Program? {
        guard let row = row(containing: id) else { return nil }
        let drawn = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
        guard let index = drawn.firstIndex(where: { $0.id == id }) else { return nil }
        return (row.channel, drawn[index], drawn[(index + 1)...].first { $0.hasListing })
    }

    private func watch(_ channel: LiveTVChannel) {
        lastChannel = channel.id
        router.watchChannel(channel, in: store)
    }
}

/// Says for a few seconds that a favorite or a collection was not saved. It
/// takes no focus.
private struct TVLiveTVActionFailure: ViewModifier {
    let store: LiveTVStore
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        let message = store.actionFailure?.message(locale: locale)
        content
            .overlay(alignment: .bottomTrailing) {
                if let message {
                    PlayerNoticeOverlay(notice: PlayerNotice(title: message, message: "", tone: .warning))
                        .padding(.bottom, SiloTheme.safePadding)
                }
            }
            .animation(.easeOut(duration: 0.2), value: message)
            .task(id: message) {
                guard let message else { return }
                AccessibilityNotification.Announcement(message).post()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                store.actionFailure = nil
            }
    }
}

/// These are native focus targets. The same button style as the filter
/// panel keeps focused text dark even when the shell supplies a pale tint.
private struct TVLiveTVTimeChoices: View {
    let store: LiveTVStore
    let close: () -> Void

    @Environment(\.locale) private var locale
    @FocusState private var nowFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let date = store.followsNow ? store.serverNow : store.windowStart?.addingTimeInterval(LiveTVGuideLoader.step) ?? store.serverNow
            if let zone = store.format(locale: locale).zoneLabel(at: date) {
                Text(.tvGuideZoneNamed(zone))
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloSecondaryText)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            Button {
                store.showNow()
                close()
            } label: {
                Label(.tvGuideNow, systemImage: "clock")
            }
            .focused($nowFocused)
            if store.canShiftEarlier {
                Button {
                    store.shiftWindow(by: -LiveTVGuideLoader.shift)
                    close()
                } label: {
                    Label(.tvGuideEarlier, systemImage: "chevron.backward")
                }
            }
            if store.canShiftLater {
                Button {
                    store.shiftWindow(by: LiveTVGuideLoader.shift)
                    close()
                } label: {
                    Label(.tvGuideLater, systemImage: "chevron.forward")
                }
            }
            Divider().overlay(Color.siloDivider)
            Button(action: close) { Label(.commonCancel, systemImage: "xmark") }
        }
        .font(.system(size: 26, weight: .medium))
        .buttonStyle(TVBrowsePanelRowStyle())
        .padding(22)
        .frame(width: 500)
        .modifier(TVSkylinePanelChrome())
        .focusSection()
        .defaultFocus($nowFocused, true)
        .onAppear { nowFocused = true }
        .onExitCommand(perform: close)
    }
}

/// The time ruler is as wide as the whole window of time. It is drawn over a
/// strip of the grid's own width, so it cannot widen the page, and follows
/// the grid's horizontal offset by moving. It is not written out again.
private struct TVLiveTVGridRuler<Ticks: View>: View {
    let scroll: LiveTVGridScroll
    @ViewBuilder let ticks: Ticks

    var body: some View {
        Color.clear
            .frame(height: 44)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
                ticks
                    .fixedSize()
                    .modifier(LiveTVFollowsTime(scroll: scroll))
            }
            .clipped()
    }
}

/// The details of one program on Apple TV: what it is, Watch, the channel's
/// favorite mark, and the way to the title in the library.
struct TVLiveTVProgramDetail: View {
    let selection: LiveTVProgramSelection
    let store: LiveTVStore
    let onWatch: (LiveTVChannel) -> Void
    let onOpenInLibrary: (String) -> Void

    @Environment(\.locale) private var locale
    @State private var model = LiveTVProgramDetailModel()
    @FocusState private var focused: Action?

    private enum Action: Hashable { case watch, favorite, library }

    private var channel: LiveTVChannel {
        store.channel(selection.channel.id) ?? selection.channel
    }

    var body: some View {
        LiveTVNow(store: store) { now in detail(at: now) }
            .modifier(TVLiveTVActionFailure(store: store))
            .task { await model.load(programId: selection.block.detailProgram?.id, store: store) }
    }

    private func detail(at now: Date) -> some View {
        let format = store.format(locale: locale)
        let block = selection.block
        let isNow = block.start <= now && block.end > now
        let hasProgram = block.hasListing
        let card = block.tvCard(on: channel, summary: selection.summary(store: store))
        let next = block.isUnlisted ? nil : selection.nextProgram(at: now, store: store, locale: locale)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        LiveTVChannelTile(channel: channel, size: 40)
                        Text(verbatim: channel.displayName)
                            .font(.siloSubheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(1)
                    }
                    Text(verbatim: block.gridTitle(locale: locale) ?? AppLanguage.string(.tvGuideNothingScheduled, locale: locale))
                        .font(.siloHeadline)
                        .marked(block.detailProgram?.mark(at: now))
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if let card, let facts = format.tvCardFacts(card, expanded: true) {
                        Text(verbatim: facts)
                            .font(.siloCaption)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(1)
                    }
                    if hasProgram {
                        HStack(spacing: 12) {
                            if isNow {
                                Text(.tvGuideOnNow)
                                    .font(.system(size: 20, weight: .bold))
                                    .textCase(.uppercase)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 3)
                                    .background(.red, in: Capsule())
                            }
                            Text(verbatim: block.whenLabel(format: format, now: now))
                                .font(.siloCaption)
                                .monospacedDigit()
                        }
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let card {
                    LiveTVCardImage(card: card)
                        .frame(width: 320, height: 180)
                        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous))
                }
            }
            if isNow && hasProgram {
                let range = block.shownRange
                LiveTVElapsed(fraction: liveTVProgress(start: range.start, end: range.end, now: now),
                              tint: channel.liveTint, thickness: 6)
            }
            if !hasProgram {
                Text(block.isUnlisted ? .tvDetailNoListingsBody
                    : isNow && !channel.isLive && next == nil ? .tvPlayerNothingPlayingBody : .tvDetailNothingScheduledBody)
                    .font(.siloBody)
                    .foregroundStyle(Color.siloSecondaryText)
            } else if let overview = model.overview ?? card?.overview {
                Text(verbatim: overview)
                    .font(.siloBody)
                    .foregroundStyle(Color.siloOnSurface.opacity(0.9))
                    .lineLimit(4)
            }
            if let next {
                Text(.tvOnNowNext(format.zonedTime(next.start), AppLanguage.isolated(next.title)))
                    .font(.siloCaption)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            Divider()
            actions(waiting: isNow && !hasProgram && !block.isUnlisted)
        }
        .padding(40)
        .frame(width: 1080)
        .modifier(TVSkylinePanelChrome())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.siloBackground.ignoresSafeArea())
        .onAppear { focused = .watch }
    }

    private func actions(waiting: Bool) -> some View {
        VStack(spacing: 6) {
            Button {
                onWatch(channel)
            } label: {
                Label(AppLanguage.string(.tvMenuWatch, locale: locale), systemImage: waiting ? "clock" : "play.fill")
            }
            .focused($focused, equals: .watch)
            .accessibilityHint(Text(.tvChannelWatch(channel.displayName)))
            Button {
                Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
            } label: {
                Label(
                    AppLanguage.string(channel.favorite ? .tvMenuRemoveFavorite : .tvMenuAddFavorite, locale: locale),
                    systemImage: channel.favorite ? "star.fill" : "star"
                )
            }
            .focused($focused, equals: .favorite)
            if let contentId = model.contentId {
                Button {
                    onOpenInLibrary(contentId)
                } label: {
                    Label(AppLanguage.string(.tvDetailOpenInLibrary, locale: locale), systemImage: "rectangle.stack")
                }
                .focused($focused, equals: .library)
            }
        }
        .font(.system(size: 26, weight: .medium))
        .buttonStyle(TVBrowsePanelRowStyle())
        .focusSection()
        .defaultFocus($focused, .watch)
    }
}

/// Every collection the profile could show, each with its own switch.
struct TVLiveTVCollectionsView: View {
    let store: LiveTVStore

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(.tvCollectionsTitle)
                .font(.siloTitle)
                .foregroundStyle(Color.siloOnSurface)
                .accessibilityAddTraits(.isHeader)
            Text(.tvCollectionsDescription)
                .font(.siloBody)
                .foregroundStyle(Color.siloSecondaryText)
            if let collections = store.manageableCollections {
                if collections.isEmpty {
                    Text(.tvCollectionsEmpty)
                        .font(.siloBody)
                        .foregroundStyle(Color.siloSecondaryText)
                        // The cover still needs something to hold focus.
                        .focusable()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(collections) { collection in
                                Button {
                                    Task { await store.setCollectionHidden(collection, hidden: !collection.hidden) }
                                } label: {
                                    HStack(spacing: 20) {
                                        Image(systemName: collection.hidden ? "circle" : "checkmark.circle.fill")
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(verbatim: collection.name)
                                            Text(.tvCollectionsChannelCount(collection.channelCount ?? collection.channelIds.count))
                                                .font(.siloCaption)
                                                .opacity(0.75)
                                        }
                                        Spacer(minLength: 0)
                                        if collection.hidden {
                                            Text(.tvCollectionsHidden)
                                                .font(.siloCaption)
                                                .opacity(0.75)
                                        }
                                    }
                                    .frame(maxWidth: 900, alignment: .leading)
                                }
                                .accessibilityAddTraits(collection.hidden ? [] : .isSelected)
                            }
                        }
                        .padding(.vertical, 12)
                    }
                    .focusSection()
                }
            } else {
                ProgressView()
                    .focusable()
            }
            Button { dismiss() } label: {
                Label(.commonDone, systemImage: "checkmark")
            }
            .buttonBorderShape(.capsule)
        }
        .padding(SiloTheme.safePadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.siloBackground.ignoresSafeArea())
        .modifier(TVLiveTVActionFailure(store: store))
        .task { await store.loadManageableCollections() }
        .onDisappear { store.closeManageableCollections() }
    }
}
#endif
