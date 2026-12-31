#if !os(tvOS)
import SwiftUI

/// Live TV on iPhone, iPad and Mac: the profile's channels and what is on.
///
/// It opens on "Guide", the time grid under a panel for the program the
/// viewer picked. "On Now" is a card per channel with what is on air. The
/// last choice is remembered on this device. Filters, favorites and hidden
/// collections are the profile's own and serve both views.
struct LiveTVGuideView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    #endif
    /// The page's own height, measured: a size class does not tell a short
    /// window from a tall one.
    @State private var pageSize: CGSize = .zero
    #if os(macOS)
    @Environment(\.dismiss) private var dismiss
    #endif

    @State private var store = LiveTVStore.shared
    @State private var selection: LiveTVProgramSelection?
    /// What the details sheet asked for, done once the sheet has closed: a
    /// player or a page presented under a closing sheet does not appear.
    @State private var afterDetails: (() -> Void)?
    @State private var showsCollections = false
    @State private var view = LiveTVGuideViewChoice.remembered()
    /// The block the Full Guide's panel shows; nil shows what the first
    /// channel has on now.
    @State private var selectedProgram: LiveTVGuideSelection?
    @State private var toastSerial = 0
    @State private var searchText = ""
    @FocusState private var searching: Bool

    private var search: LiveTVChannelSearch { LiveTVChannelSearch(searchText) }
    private var unavailable: Bool { LiveTVFeatureStore.shared.isKnownUnavailable }

    /// The Mac, and a server without live channels, load whole scheduled
    /// lineups. Both views search those same visible stations.
    private var visibleGuide: LiveTVGuideWindow? {
        guard var guide = store.guide else { return nil }
        let query = search
        if !query.isEmpty { guide.rows.removeAll { !query.matches($0.channel) } }
        return guide
    }

    private var visibleCards: [LiveTVOnNowItem]? {
        guard let cards = store.onNow?.items else { return nil }
        let query = search
        return query.isEmpty ? cards : cards.filter { query.matches($0.channel) }
    }

    private var canResume: Bool {
        guard search.isEmpty, store.filter == .all, store.listing.completeScope == nil,
              store.startChannelId != nil else { return false }
        switch view {
        case .onNow: return store.onNowLoad == .loaded && store.onNow?.items.isEmpty == false
        case .fullGuide: return store.guideLoad == .loaded && store.guide?.rows.isEmpty == false
        }
    }

    #if os(macOS)
    /// True when the guide was pushed onto the stack rather than shown as a
    /// sidebar root: it then draws its own Back.
    private var isPushed: Bool { router.visiblePushedRoutes.contains(.liveTV) }
    #endif

    private var isCompact: Bool {
        #if os(macOS)
        false
        #else
        horizontalSizeClass == .compact
        #endif
    }

    private var format: LiveTVFormat { store.format(locale: locale) }

    /// Under this height the full header and panel leave the grid less than
    /// a few rows.
    private static let shortPageHeight: CGFloat = 700

    /// Too little height for the full header and panel above a grid: a small
    /// phone, a short window, or text at an accessibility size, where both
    /// grow. The header folds into fewer rows and the panel into one. (An
    /// iPhone browses in portrait only, so "on its side" is not a case.)
    private var isShort: Bool {
        pageSize.height < Self.shortPageHeight || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(spacing: 0) {
            if unavailable {
                header
            } else {
                #if os(iOS)
                if store.usesLiveGuide { liveHeader } else { header }
                #else
                header
                #endif
            }
            content
        }
        #if os(macOS)
        // Reserve the bottom of the grid while the floating Undo control is present.
        .padding(.bottom, toast == nil ? 0 : 80)
        #endif
        .onGeometryChange(for: CGSize.self) { $0.size } action: { pageSize = $0 }
        .siloPageBackground()
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        // The player's channel list may have changed the filter or the page.
        .onChange(of: store.stream.expanded) { _, expanded in
            if !expanded { show(view) }
        }
        #endif
        .task {
            store.activate()
            store.noteKindList(.guide, onScreen: true)
            show(view)
            await store.openLineup()
        }
        .task(id: store.homeRequestID) {
            if store.openHomeDestination(using: router) {
                searchText = ""
                selectedProgram = nil
                view = .onNow
            }
        }
        .onDisappear {
            store.noteKindList(.guide, onScreen: false)
            store.deactivate()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.cameToFront() }
        }
        .onChange(of: store.fullGuideRequests) { _, _ in
            searchText = ""
            view = .fullGuide
        }
        .onChange(of: view) { _, next in
            show(next)
        }
        .onChange(of: store.usesLiveGuide) { _, _ in searchText = "" }
        .sheet(item: $selection, onDismiss: {
            afterDetails?()
            afterDetails = nil
        }) { selection in
            LiveTVProgramDetailView(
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
        .sheet(isPresented: $showsCollections) {
            LiveTVCollectionsView(store: store)
        }
        .undoToast(
            toast,
            onAction: {
                if store.actionFailure == nil {
                    Task { await store.undoHide() }
                } else {
                    store.actionFailure = nil
                }
            },
            onTimeout: { _ in
                store.hiddenCollection = nil
                store.actionFailure = nil
            }
        )
        .onChange(of: store.hiddenCollection) { _, _ in toastSerial += 1 }
        .onChange(of: store.actionFailure) { _, _ in toastSerial += 1 }
    }

    // MARK: Header

    #if os(iOS)
    private var liveHeader: some View {
        VStack(spacing: 9) {
            LiveTVBrowseBar(
                store: store, guideZone: guideZone,
                manageCollections: { showsCollections = true }
            )
            .clearsWindowControls()
            viewSwitch
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
    #endif

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                #if os(macOS)
                if isPushed {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.backward")
                            .font(.body.weight(.semibold))
                            .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.commonBack))
                }
                #endif
                VStack(alignment: .leading, spacing: 2) {
                    Text(.tvTitle)
                        .font(.title2.bold())
                        .foregroundStyle(Color.siloOnSurface)
                        .accessibilityAddTraits(.isHeader)
                    if !unavailable, let zone = guideZone {
                        Text(.tvGuideZoneNamed(zone))
                            .font(.caption)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                    if !unavailable, view == .fullGuide, let day = dayLabel {
                        Text(verbatim: day)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
                Spacer(minLength: 8)
                if canResume, !unavailable {
                    let target = store.startChannelName.map { LocalizedStringResource.tvChannelWatch(AppLanguage.isolated($0)) }
                        ?? .tvMenuWatch
                    Button {
                        Task {
                            if let channel = await store.resolveStartChannel() {
                                watch(channel)
                            }
                        }
                    } label: {
                        Label(AppLanguage.string(target, locale: locale), systemImage: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.black)
                    .background(Capsule().fill(Color.siloOnSurface))
                    .help(Text(target))
                    .keyboardShortcut(.defaultAction)
                }
                if !unavailable { filterMenu }
                #if os(iOS)
                HeaderProfileMenu()
                #endif
            }
            .clearsWindowControls()

            if !unavailable {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        viewSwitch.fixedSize()
                        if view == .fullGuide { windowControls.fixedSize() }
                        Spacer(minLength: 0)
                        searchField.frame(minWidth: 150, maxWidth: 260)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        viewSwitch
                        HStack {
                            if view == .fullGuide { windowControls }
                            searchField
                        }
                    }
                }
            }
        }
        .padding(.horizontal, SiloTheme.safePadding)
        .padding(.top, SiloTheme.smallPadding)
        .padding(.bottom, 10)
    }

    /// The view switch. Only the viewer's own pick is remembered, not the On
    /// Now that a Home row opens. Each starts over at the first channel, and
    /// Guide at now, also when it is on screen already.
    private func pick(_ choice: LiveTVGuideViewChoice) {
        choice.remember()
        if choice == .fullGuide {
            selectedProgram = nil
            store.resetGuide()
        } else {
            store.resetOnNow()
        }
        view = choice
    }

    @ViewBuilder private var viewSwitch: some View {
        #if os(iOS)
        if dynamicTypeSize >= .xxLarge || voiceOver {
            // The native segmented picker keeps its small fixed label size, and
            // may not hear VoiceOver press the segment that is selected.
            HStack(spacing: 4) {
                largeSegment(.fullGuide, title: .tvGuideGuide)
                largeSegment(.onNow, title: .tvViewOnNow)
            }
            .padding(3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 15))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(.tvViewLabel))
        } else {
            segmentedPicker
        }
        #else
        segmentedPicker
        #endif
    }

    #if os(iOS)
    private func largeSegment(_ choice: LiveTVGuideViewChoice, title: LocalizedStringResource) -> some View {
        Button { pick(choice) } label: {
            Text(title)
                .font(.subheadline.bold())
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(view == choice ? Color.black : Color.siloOnSurface)
                .background(view == choice ? Color.siloOnSurface : .clear, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(view == choice ? .isSelected : [])
    }
    #endif

    private var segmentedPicker: some View {
        LiveTVViewSwitch(
            titles: LiveTVViewSwitch.choices.map {
                AppLanguage.string($0 == .fullGuide ? .tvGuideGuide : .tvViewOnNow, locale: locale)
            },
            label: AppLanguage.string(.tvViewLabel, locale: locale), selection: view, pick: pick
        )
    }

    private var guideZone: String? {
        if view == .fullGuide, let guide = store.guide,
           format.zone.secondsFromGMT(for: guide.start) != format.zone.secondsFromGMT(for: guide.end) {
            return format.zone.localizedName(for: .shortGeneric, locale: locale) ?? format.zone.identifier
        }
        return format.zoneLabel(at: displayedDate)
    }

    private var displayedDate: Date {
        guard view == .fullGuide, !store.followsNow, let start = store.windowStart else { return store.serverNow }
        return start.addingTimeInterval(LiveTVGuideLoader.step)
    }

    private var dayLabel: String? {
        let date = displayedDate
        guard !LiveTVTimeZone.isSameDay(date, store.serverNow, in: store.displayTimeZone) else { return nil }
        return format.day(date)
    }

    private var filterMenu: some View {
        Menu {
            Picker(selection: Binding<LiveTVStore.Filter?>(
                get: { store.listing.group == nil ? store.filter : nil },
                set: { if let filter = $0 { store.setFilter(filter) } }
            )) {
                if let group = store.listing.group {
                    Text(verbatim: group).tag(nil as LiveTVStore.Filter?)
                }
                Label(AppLanguage.string(.tvGuideAll, locale: locale), systemImage: "rectangle.stack")
                    .tag(LiveTVStore.Filter.all)
                Label(AppLanguage.string(.tvGuideFavorites, locale: locale), systemImage: "star")
                    .tag(LiveTVStore.Filter.favorites)
                ForEach(store.collections) { collection in
                    Text(verbatim: collection.name).tag(LiveTVStore.Filter.collection(collection.id))
                }
            } label: { Text(.tvGuideFilterLabel) }
            .pickerStyle(.inline)
            if store.listing.group != nil {
                Button(.filtersClear) { store.setFilter(.all) }
            }
            Divider()
            LiveTVKindMenu(store: store)
            LiveTVGuideColorPicker(store: store)
            Divider()
            Button { showsCollections = true } label: {
                Label(AppLanguage.string(.tvMenuCollectionsDetail, locale: locale), systemImage: "square.stack.3d.up")
            }
            if case .collection(let id) = store.filter, let collection = store.collections.first(where: { $0.id == id }) {
                Button(role: .destructive) {
                    Task { await store.hideCollection(collection) }
                } label: {
                    Label(AppLanguage.string(.tvGuideHideCollection, locale: locale), systemImage: "eye.slash")
                }
            }
        } label: {
            Label(store.filterSummary(locale: locale), systemImage: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease")
                .lineLimit(1)
                .frame(maxWidth: 220, alignment: .trailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: min(240, max(110, pageSize.width * 0.34)))
        .accessibilityHint(Text(.tvGuideFilterLabel))
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            #if os(macOS)
            LiveTVSearchField(text: $searchText)
                .focused($searching)
            #else
            TextField(text: $searchText) { Text(.searchTitle) }
                .textFieldStyle(.plain)
                .focused($searching)
            #endif
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searching = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.filtersClear))
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 32)
        .background(.quaternary, in: Capsule())
    }

    private var windowControls: some View {
        HStack(spacing: 8) {
            Button {
                store.shiftWindow(by: -LiveTVGuideLoader.shift)
            } label: {
                Label(AppLanguage.string(.tvGuideEarlier, locale: locale), systemImage: "chevron.backward")
            }
            .disabled(!store.canShiftEarlier)
            Button {
                store.shiftWindow(by: LiveTVGuideLoader.shift)
            } label: {
                Label(AppLanguage.string(.tvGuideLater, locale: locale), systemImage: "chevron.forward")
                    .labelStyle(LiveTVTrailingIconLabelStyle())
            }
            .disabled(!store.canShiftLater)
            Spacer(minLength: 0)
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .tint(Color.siloOnSurface)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if unavailable {
            // Turned off on the server, or this profile may not use it.
            EmptyStateView(
                icon: "tv",
                title: AppLanguage.string(.tvUnavailableTitle, locale: locale),
                subtitle: AppLanguage.string(.tvUnavailableBody, locale: locale)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if view == .onNow {
            onNowContent
        } else {
            guideContent
        }
    }

    @ViewBuilder
    private var onNowContent: some View {
        if let items = visibleCards, store.onNowLoad != .failed || !items.isEmpty {
            if items.isEmpty {
                emptyState
            } else {
                LiveTVOnNowView(
                    store: store, items: items,
                    onDetails: { channel, block in
                        selection = LiveTVProgramSelection(channel: channel, block: block)
                    },
                    onWatch: watch
                )
            }
        } else if store.onNowLoad == .failed {
            failure(.tvOnNowLoadFailed) { store.showOnNow() }
        } else {
            ProgressView {
                Text(.tvOnNowLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var guideContent: some View {
        if let guide = visibleGuide, store.guideLoad != .failed || !guide.rows.isEmpty {
            if guide.rows.isEmpty {
                emptyState
            } else {
                let hero = store.usesLiveGuide ? nil : heroSelection(in: guide)
                VStack(spacing: isShort ? 6 : 12) {
                    if let hero {
                        LiveTVGuideHero(
                            channel: hero.row.channel, block: hero.block,
                            summary: hero.block.detailProgram?.mediaItemId.flatMap { guide.summaries[$0] },
                            following: hero.following, summaries: guide.summaries, store: store,
                            isCompact: isCompact || pageSize.width < 850, isOneLine: isShort || isCompact,
                            onDetails: { selection = LiveTVProgramSelection(channel: hero.row.channel, block: hero.block) },
                            onWatch: watch,
                            onOpenInLibrary: { router.navigate(to: .itemDetail(contentId: $0)) }
                        )
                        .padding(.horizontal, SiloTheme.safePadding)
                    }
                    LiveTVGuideGrid(
                        guide: guide,
                        store: store,
                        metrics: (isCompact || pageSize.width < 680
                            ? LiveTVGridMetrics.compact(width: pageSize.width) : .regular).adjusted(for: dynamicTypeSize),
                        selected: hero?.block.id,
                        onRestore: { selectedProgram = LiveTVGuideSelection($0) },
                        onDetails: { row, block in selection = LiveTVProgramSelection(channel: row, block: block) },
                        onSelect: { block in
                            guard store.usesLiveGuide, let row = guide.row(for: block.channelId) else {
                                selectedProgram = LiveTVGuideSelection(block)
                                return
                            }
                            if block.start <= store.serverNow, store.serverNow < block.end,
                               block.program != nil || block.shortProgramCount > 0 {
                                watch(row.channel)
                            } else {
                                selection = LiveTVProgramSelection(channel: row.channel, block: block)
                            }
                        },
                        onWatch: watch,
                        onToggleFavorite: { channel in
                            Task { await store.setFavorite(channelId: channel.id, favorite: !channel.favorite) }
                        }
                    )
                    .opacity(store.guideLoad == .loading ? 0.5 : 1)
                    #if os(iOS)
                    // Past this size two channels fill the page and names break.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                    #endif
                }
            }
        } else if store.guideLoad == .failed {
            failure(.tvGuideLoadFailed) { store.reloadGuide() }
        } else {
            ProgressView {
                Text(.tvGuideLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func failure(_ title: LocalizedStringResource, retry: @escaping () -> Void) -> some View {
        EmptyStateView(icon: "exclamationmark.triangle", title: AppLanguage.string(title, locale: locale)) {
            Button(.commonTryAgain, action: retry).siloPrimaryButton().fixedSize()
        }
    }

    /// The program the panel shows: the one the viewer picked while it is
    /// still in the window, else what the first channel shows now.
    private func heroSelection(
        in guide: LiveTVGuideWindow
    ) -> (row: LiveTVGuideChannelRow, block: LiveTVGuideBlock, following: [LiveTVGuideBlock])? {
        func found(_ row: LiveTVGuideChannelRow, _ block: LiveTVGuideBlock) -> (LiveTVGuideChannelRow, LiveTVGuideBlock, [LiveTVGuideBlock]) {
            let later = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
                .lazy.filter { $0.start >= block.end && $0.hasListing }
            return (row, block, Array(later.prefix(3)))
        }
        if let selected = selectedProgram?.resolve(in: guide) {
            return found(selected.row, selected.block)
        }
        let now = store.serverNow
        for row in guide.rows {
            let drawn = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
            if let block = drawn.first(where: { $0.start <= now && $0.end > now && $0.hasListing }) {
                return found(row, block)
            }
        }
        guard let row = guide.rows.first,
              let block = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram).first else { return nil }
        return found(row, block)
    }

    #if os(macOS)
    /// The Mac reads only scheduled channels, so a list can be empty for a
    /// profile that has live ones.
    private var onlyUnsupportedStations: Bool {
        let isEmpty = view == .onNow ? store.onNow?.items.isEmpty : store.guide?.rows.isEmpty
        guard isEmpty == true, store.listing.kind == nil, LiveTVFeatureStore.shared.supportsLive else { return false }
        switch store.filter {
        case .all: return true
        case .favorites: return false
        case .collection(let id):
            let collection = store.collections.first { $0.id == id }
            return (collection?.channelCount ?? collection?.channelIds.count ?? 0) > 0
        }
    }
    #endif

    @ViewBuilder
    private var emptyState: some View {
        #if os(macOS)
        if onlyUnsupportedStations {
            EmptyStateView(icon: "tv.slash", title: AppLanguage.string(.tvUnavailableTitle, locale: locale),
                           subtitle: AppLanguage.string(.tvGuideScheduledOnly, locale: locale)) {
                if store.filter != .all || store.listing.group != nil {
                    Button(.tvGuideAll) { store.clearFilters() }.buttonStyle(.bordered)
                }
            }
        } else {
            filteredEmptyState
        }
        #else
        filteredEmptyState
        #endif
    }

    @ViewBuilder
    private var filteredEmptyState: some View {
        if store.isEmptyOfKind, search.isEmpty {
            LiveTVNothingOfKind(store: store).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !search.isEmpty || (!store.usesLiveGuide && store.listing.group != nil) {
            EmptyStateView(icon: "magnifyingglass", title: AppLanguage.string(.searchEmpty, locale: locale)) {
                Button(search.isEmpty ? LocalizedStringResource.filtersClear : .settingsSearchClear) {
                    if search.isEmpty { store.setFilter(.all) } else { searchText = "" }
                }
                .buttonStyle(.bordered)
            }
        } else {
            listingEmptyState
        }
    }

    @ViewBuilder
    private var listingEmptyState: some View {
        #if os(iOS)
        if !store.listing.search.isEmpty || store.listing.completeScope != nil {
            LiveTVNoMatches(store: store)
        } else {
            emptyLineup
        }
        #else
        emptyLineup
        #endif
    }

    private var emptyLineup: some View {
        let text = store.filter.emptyText
        return EmptyStateView(
            icon: text.icon, title: AppLanguage.string(text.title, locale: locale),
            subtitle: AppLanguage.string(text.body, locale: locale)
        ) {
            if store.filter != .all { Button(.tvGuideAll) { store.clearFilters() }.buttonStyle(.bordered) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Actions

    /// Reads what the chosen view shows. "On Now" has no Earlier or Later;
    /// the Full Guide comes back where the viewer left it, or at now.
    private func show(_ choice: LiveTVGuideViewChoice) {
        switch choice {
        case .onNow: store.showOnNow()
        case .fullGuide: store.showGuide()
        }
    }

    private func watch(_ channel: LiveTVChannel) {
        router.watchChannel(channel, in: store)
    }

    private var toast: UndoToastContent? {
        if let failure = store.actionFailure {
            return UndoToastContent(
                id: toastSerial, message: failure.message(locale: locale),
                actionTitle: AppLanguage.string(.commonDone, locale: locale)
            )
        }
        if let hidden = store.hiddenCollection {
            return UndoToastContent(
                id: toastSerial,
                message: AppLanguage.string(.tvCollectionsHiddenNotice(hidden.collection.name), locale: locale),
                actionTitle: AppLanguage.string(.tvCollectionsUndo, locale: locale)
            )
        }
        return nil
    }
}

private struct LiveTVTrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon
        }
    }
}

#endif
