import SwiftUI

#if os(iOS) || os(tvOS)

/// A shared channel picker for the phone, the remote and the player.
struct LiveTVFilters: View {
    let store: LiveTVStore
    var close: (() -> Void)?
    var selectRecent: ((LiveTVChannel) -> Void)?
    var manageCollections: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var groups: [LiveTVGroup] = []
    @State private var cursor: String?
    @State private var failed = false
    @State private var loading = false
    #if os(iOS)
    @State private var groupSearch = ""
    #endif
    #if os(tvOS)
    private struct Scope: Hashable {
        let filter: LiveTVStore.Filter
        var group: String?
    }

    @FocusState private var focused: Scope?
    @Namespace private var scope
    @State private var showsKinds = false
    @State private var showsColors = false
    /// A chosen kind closes the panel once its own list is gone.
    @State private var choseKind = false
    #endif

    var body: some View {
        #if os(tvOS)
        panel
            .task { await load() }
        #else
        NavigationStack {
            List {
                if groupSearch.isEmpty {
                    Section {
                        kindPicker
                        // Only the guide page has cells to color.
                        if manageCollections != nil { LiveTVGuideColorPicker(store: store) }
                    }
                    primaryChoices
                }
                if groupSearch.isEmpty, let manageCollections {
                    Button { manageCollections() } label: {
                        Label(AppLanguage.string(.tvMenuCollectionsDetail, locale: locale), systemImage: "square.stack.3d.up")
                    }
                }
                if !shownCollections.isEmpty {
                    Section { collections } header: { Text(.tvCollectionsTitle) }
                }
                if groupSearch.isEmpty, selectRecent != nil, !store.recentChoices.isEmpty {
                    Section { recentChoices } header: { Text(.setupRecent) }
                }
                Section { channelGroups }
            }
            .searchable(text: $groupSearch, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle(Text(.tvGuideFilterLabel))
            .navigationBarTitleDisplayMode(.inline)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(.commonDone) { dismiss() } }
            }
        }
        .task { await load() }
        #endif
    }

    #if os(iOS)
    /// A page of its own: each type stands beside its color in the guide.
    private var kindPicker: some View {
        Picker(selection: Binding(get: { store.listing.kind }, set: { store.setKind($0) })) {
            Text(.webTvTypeFilterAll).tag(nil as LiveTVProgramKind?)
            ForEach(LiveTVProgramKind.allCases) { LiveTVKindLabel(kind: $0).tag($0 as LiveTVProgramKind?) }
        } label: { Text(.webTvTypeFilterLabel) }
        .pickerStyle(.navigationLink)
    }
    #endif

    @ViewBuilder private var primaryChoices: some View {
        choice(AppLanguage.string(.tvGuideAll, locale: locale), icon: "rectangle.stack", filter: .all)
        choice(AppLanguage.string(.tvGuideFavorites, locale: locale), icon: "star", filter: .favorites)
    }

    #if os(iOS)
    /// A lineup can have hundreds of groups. Collections are searched too.
    private func matches(_ name: String) -> Bool {
        let words = groupSearch.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { name.localizedStandardContains($0) }
    }
    private var shownGroups: [LiveTVGroup] { groups.filter { matches($0.name) } }
    private var shownCollections: [LiveTVCollection] { store.collections.filter { matches($0.name) } }
    #else
    private var shownGroups: [LiveTVGroup] { groups }
    private var shownCollections: [LiveTVCollection] { store.collections }
    #endif

    private var collections: some View {
        ForEach(shownCollections) { collection in
            choice(collection.name, icon: "square.stack", filter: .collection(collection.id))
        }
    }

    private var recentChoices: some View {
        ForEach(store.recentChoices) { channel in
            Button {
                if let close { close() } else { dismiss() }
                selectRecent?(channel)
            } label: {
                HStack {
                    LiveTVChannelTile(channel: channel, size: 32)
                    Text(verbatim: channel.displayName).lineLimit(1)
                    Spacer()
                }
            }
        }
    }

    @ViewBuilder private var channelGroups: some View {
        #if os(tvOS)
        // The group in use is a choice before its page arrives, so the panel
        // can open on it. Its name keeps the button, and focus, in place.
        let missing = [store.listing.group].compactMap { $0 }.filter { name in !groups.contains { $0.name == name } }
        ForEach(missing + groups.map(\.name), id: \.self) { name in
            choice(name, icon: "tv", filter: .all, group: name, count: groups.first { $0.name == name }?.channelCount)
        }
        #else
        ForEach(shownGroups) { group in
            choice(group.name, icon: "tv", filter: .all, group: group.name, count: group.channelCount)
        }
        #endif
        if loading {
            ProgressView().frame(maxWidth: .infinity)
        } else if failed {
            Button(.commonRetry) { Task { await load() } }
        } else if cursor != nil {
            Button(.detailMore) { Task { await load() } }
        }
    }

    #if os(tvOS)
    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(.tvGuideFilterLabel)
                .font(.system(size: 34, weight: .semibold))
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .accessibilityAddTraits(.isHeader)
            Divider().overlay(Color.siloDivider)
            settings
            Divider().overlay(Color.siloDivider)
            // Replacing the entire stack when a group page arrives would
            // remove the current focus target while the panel is open.
            ScrollView { choices.padding(.vertical, 4) }
                .scrollBounceBehavior(.basedOnSize)
            if let manageCollections {
                Divider().overlay(Color.siloDivider)
                Button(action: manageCollections) {
                    HStack(spacing: 18) {
                        Image(systemName: "square.stack.3d.up").frame(width: 34)
                        Text(.tvCollectionsTitle).lineLimit(1)
                        Spacer(minLength: 12)
                        Image(systemName: "chevron.forward").font(.system(size: 20, weight: .bold)).opacity(0.65)
                    }
                }
            }
        }
        .font(.system(size: 26, weight: .medium))
        .buttonStyle(TVBrowsePanelRowStyle())
        .padding(22)
        .frame(width: 630)
        // A channel can play beside it, in the player and in the guide. Not
        // tied to that: a change while the panel is open would lose focus.
        .modifier(TVSkylinePanelChrome(overVideo: true))
        .frame(maxHeight: 720)
        .focusScope(scope)
        .focusSection()
        // Open on the choice in use, and let the viewer keep focus while
        // further pages load.
        .defaultFocus($focused, Scope(filter: store.filter, group: store.listing.group))
        .onAppear {
            focused = Scope(filter: store.filter, group: store.listing.group)
        }
        .onExitCommand { if let close { close() } else { dismiss() } }
    }

    /// What narrows or colors whatever is chosen below.
    private var settings: some View {
        VStack(spacing: 5) {
            setting(.webTvTypeFilterLabel) { showsKinds = true } value: {
                if let kind = store.listing.kind { LiveTVKindLabel(kind: kind) } else { Text(.webTvTypeFilterAll) }
            }
            .tvFocusCover(isPresented: showsKinds, onDismiss: {
                guard choseKind else { return }
                choseKind = false
                if let close { close() } else { dismiss() }
            }) {
                TVLiveTVChoicePanel(
                    title: .webTvTypeFilterLabel, choices: [nil] + LiveTVProgramKind.allCases.map(Optional.some),
                    selected: store.listing.kind,
                    choose: {
                        choseKind = $0 != store.listing.kind
                        store.setKind($0)
                        showsKinds = false
                    },
                    close: { showsKinds = false }
                ) { kind in
                    if let kind { LiveTVKindLabel(kind: kind) } else { Text(.webTvTypeFilterAll) }
                }
            }
            // Only the guide page has cells to color.
            if manageCollections != nil {
                setting(.webTvGuideColorByLabel) { showsColors = true } value: { Text(store.guideColor.name) }
                    .tvFocusCover(isPresented: showsColors) {
                        TVLiveTVChoicePanel(
                            title: .webTvGuideColorByLabel, choices: LiveTVGuideColor.allCases, selected: store.guideColor,
                            choose: {
                                store.guideColor = $0
                                showsColors = false
                            },
                            close: { showsColors = false }
                        ) { Text($0.name) }
                    }
            }
        }
    }

    private func setting(
        _ title: LocalizedStringResource, open: @escaping () -> Void, @ViewBuilder value: () -> some View
    ) -> some View {
        Button(action: open) {
            HStack(spacing: 18) {
                Text(title).lineLimit(1)
                Spacer(minLength: 12)
                value().lineLimit(1).font(.system(size: 24)).opacity(0.8)
                Image(systemName: "chevron.forward").font(.system(size: 20, weight: .bold)).opacity(0.65)
            }
        }
    }

    private var choices: some View {
        VStack(spacing: 5) {
            primaryChoices
            if !store.collections.isEmpty {
                Divider().padding(.vertical, 6)
                collections
            }
            if selectRecent != nil, !store.recentChoices.isEmpty {
                Divider().padding(.vertical, 6)
                Text(.setupRecent).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                recentChoices
            }
            if !groups.isEmpty || loading || failed || store.listing.group != nil {
                Divider().padding(.vertical, 6)
                channelGroups
            }
        }
    }
    #endif

    private func load() async {
        guard store.usesLiveGuide, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await SiloAPI.shared.apiV2Client.liveTVGroups(cursor: cursor)
            try Task.checkCancellation()
            var known = Set(groups.map(\.id))
            groups += page.items.filter { known.insert($0.id).inserted }
            cursor = page.page?.hasMore == true ? page.page?.nextCursor : nil
            failed = false
            #if os(iOS)
            // A search can only find what has been read.
            if cursor != nil, groups.count < 5_000 {
                loading = false
                await load()
            }
            #endif
        } catch {
            if LiveTVRefusal(error) == .invalidCursor {
                groups = []
                cursor = nil
            }
            failed = true
        }
    }

    private func choice(_ name: String, icon: String, filter: LiveTVStore.Filter,
                        group: String? = nil, count: Int? = nil) -> some View {
        let selected = store.filter == filter && store.listing.group == group
        return Button {
            store.setFilter(filter, group: group)
            if let close { close() } else { dismiss() }
        } label: {
            #if os(tvOS)
            HStack(spacing: 18) {
                Image(systemName: icon).frame(width: 34)
                Text(verbatim: name).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 12)
                if let count {
                    Text(count, format: .number).font(.system(size: 23)).monospacedDigit().opacity(0.7)
                        .accessibilityLabel(Text(.tvCollectionsChannelCount(count)))
                }
                if selected { Image(systemName: "checkmark").font(.system(size: 22, weight: .bold)) }
            }
            #else
            HStack {
                Image(systemName: icon)
                Text(verbatim: name)
                Spacer()
                if let count { Text(count, format: .number).foregroundStyle(.secondary) }
                if selected { Image(systemName: "checkmark") }
            }
            #endif
        }
        #if os(tvOS)
        .focused($focused, equals: Scope(filter: filter, group: group))
        .accessibilityAddTraits(selected ? .isSelected : [])
        #endif
    }
}

#endif

#if os(tvOS)
/// A short list over the filter panel. It opens on the choice in use.
private struct TVLiveTVChoicePanel<Choice: Hashable, Row: View>: View {
    let title: LocalizedStringResource
    let choices: [Choice]
    let selected: Choice
    let choose: (Choice) -> Void
    let close: () -> Void
    @ViewBuilder let row: (Choice) -> Row
    @FocusState private var focused: Choice?

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.system(size: 34, weight: .semibold))
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
                Divider().overlay(Color.siloDivider)
                VStack(spacing: 5) {
                    ForEach(choices, id: \.self) { choice in
                        Button { choose(choice) } label: {
                            HStack(spacing: 18) {
                                row(choice)
                                Spacer(minLength: 12)
                                if choice == selected {
                                    Image(systemName: "checkmark").font(.system(size: 22, weight: .bold))
                                }
                            }
                        }
                        .focused($focused, equals: choice)
                        .accessibilityAddTraits(choice == selected ? .isSelected : [])
                    }
                }
            }
            .font(.system(size: 26, weight: .medium))
            .buttonStyle(TVBrowsePanelRowStyle())
            .padding(22)
            .frame(width: 520)
            .modifier(TVSkylinePanelChrome(overVideo: true))
            .focusSection()
            .defaultFocus($focused, selected)
        }
        .onExitCommand(perform: close)
    }
}
#endif

extension LiveTVStore {
    func scopeName(locale: Locale) -> String {
        if let group = listing.group { return group }
        switch filter {
        case .all: return AppLanguage.string(.tvGuideAll, locale: locale)
        case .favorites: return AppLanguage.string(.tvGuideFavorites, locale: locale)
        case .collection(let id):
            return collections.first { $0.id == id }?.name ?? AppLanguage.string(.tvCollectionsTitle, locale: locale)
        }
    }

    /// The scope and the kind it is narrowed to. The kind comes first, since
    /// a long group name is cut at its end.
    func filterSummary(locale: Locale) -> String {
        guard let kind = listing.kind else { return scopeName(locale: locale) }
        let name = AppLanguage.string(kind.name, locale: locale)
        guard filter != .all || listing.group != nil else { return name }
        return "\(name) · \(scopeName(locale: locale))" // i18n-ignore: punctuation between two filters
    }

}

#if os(iOS) || os(tvOS)
private extension LiveTVStore {
    /// Reuse current rows so changing a filter or hiding a station cannot
    /// leave a stale shortcut in the player's Recent section.
    var recentChoices: [LiveTVChannel] {
        guard !stream.recent.isEmpty, let items = channelBrowserItems(search: "") else { return [] }
        return stream.recent.compactMap { recent in
            guard recent.id != stream.channel?.id else { return nil }
            return items.first { $0.id == recent.id }?.channel
        }
    }
}

#if os(iOS)
/// What a button outside the browse bar asks it to open.
enum LiveTVBrowseRequest { case filters, search }

/// What stands above a list of channels.
enum LiveTVBrowserHeader {
    case full
    /// Filter, search and "Done" in one line that ends before the window's
    /// rounded corner.
    case line(cornerClearance: CGFloat)
    /// Only the search field, while it is open. The buttons stand elsewhere.
    case field(Binding<LiveTVBrowseRequest?>)
}
#endif

/// Keep the current scope visible, and reveal the keyboard only on request.
struct LiveTVBrowseBar: View {
    #if os(tvOS)
    static let spacing: CGFloat = 20
    @FocusState private var searchButtonFocused: Bool
    let onSearchChange: (Bool) -> Void
    #else
    static let spacing: CGFloat = 8
    #endif

    let store: LiveTVStore
    #if os(iOS)
    var title: LocalizedStringResource? = .tvTitle
    var guideZone: String?
    #endif
    var localSearch: Binding<String>?
    #if os(tvOS)
    let presentFilters: () -> Void
    #else
    var selectRecent: ((LiveTVChannel) -> Void)?
    /// Set where the buttons stand elsewhere. The bar is then only the field.
    var request: Binding<LiveTVBrowseRequest?>?
    /// Ends the line of a narrow list, where the buttons are icons.
    var close: (() -> Void)?
    var manageCollections: (() -> Void)?
    @State private var showingFilters = false
    @State private var pendingRecentID: String?
    @State private var manageAfterDismissal = false
    #endif
    private var query: String { localSearch?.wrappedValue ?? store.listing.search }

    private func search(_ text: String) {
        if let localSearch { localSearch.wrappedValue = LiveTVListing.terms(text) }
        else { store.search(text) }
    }

    @State private var searching = false
    @State private var text = ""
    @FocusState private var editing: Bool
    @Environment(\.locale) private var locale

    private var controls: some View {
        HStack(spacing: Self.spacing) {
            if searching {
                HStack(spacing: Self.spacing) {
                    #if os(iOS)
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    #endif
                    #if os(tvOS)
                    TextField(text: $text, prompt: Text(verbatim: "")) { Text(.searchTitle) }
                        .focused($editing)
                        .overlay(alignment: .leading) {
                            if text.isEmpty {
                                Text(.searchTitle)
                                    .foregroundStyle(editing ? Color.black : Color.white)
                                    .padding(.horizontal, 28)
                                    .accessibilityHidden(true)
                                    .allowsHitTesting(false)
                            }
                        }
                        .onAppear { if text.isEmpty { editing = true } }
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { search(text); editing = false }
                    #else
                    TextField(text: $text) { Text(.searchTitle) }
                        .focused($editing)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { search(text); editing = false }
                    #endif
                    if !text.isEmpty {
                        Button {
                            text = ""
                            search("")
                            editing = true
                        } label: {
                            #if os(tvOS)
                            Image(systemName: "xmark")
                            #else
                            Image(systemName: "xmark.circle.fill").frame(minWidth: 36, minHeight: 44)
                            #endif
                        }
                        #if os(tvOS)
                        .buttonBorderShape(.circle)
                        #endif
                        .accessibilityLabel(Text(.filtersClear))
                    }
                }
                #if os(iOS)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.quaternary, in: Capsule())
                #endif
                Button(.commonCancel) {
                    editing = false
                    text = ""
                    search("")
                    searching = false
                }
            } else {
                #if os(iOS)
                if request != nil {
                    EmptyView()
                } else if let title {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Self.spacing) {
                            VStack(alignment: .leading, spacing: 1) {
                                pageTitle(title)
                                zoneCaption(guideZone)
                            }
                            Spacer(minLength: 0)
                            // A name that would be cut short here takes the
                            // second layout instead.
                            browseActions(spread: false).fixedSize()
                            HeaderProfileMenu()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: Self.spacing) {
                                pageTitle(title)
                                Spacer(minLength: 0)
                                zoneCaption(guideZone)
                                    .multilineTextAlignment(.trailing)
                                HeaderProfileMenu()
                            }
                            HStack(spacing: Self.spacing) {
                                browseActions()
                            }
                        }
                    }
                } else if let close {
                    LiveTVSideBar(axis: .horizontal) { LiveTVBrowseButtons(store: store) { open($0) } }
                    Spacer(minLength: 0)
                    LiveTVSideBar(axis: .horizontal) {
                        LiveTVSideButton(.commonDone, systemImage: "checkmark", action: close)
                    }
                } else {
                    browseActions()
                }
                #else
                browseActions()
                #endif
            }
        }
    }

    private var platformControls: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 2) {
            controls
            if searching { zoneCaption(guideZone) }
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showingFilters, onDismiss: {
            if let id = pendingRecentID {
                pendingRecentID = nil
                if let current = store.recentChoices.first(where: { $0.id == id }) { selectRecent?(current) }
            } else if manageAfterDismissal {
                manageAfterDismissal = false
                manageCollections?()
            }
        }) {
            LiveTVFilters(store: store, selectRecent: selectRecent == nil ? nil : { pendingRecentID = $0.id },
                          manageCollections: manageCollections == nil ? nil : {
                manageAfterDismissal = true
                showingFilters = false
            })
        }
        #else
        controls
        .onChange(of: searching) { _, active in
            onSearchChange(active)
            // Cancel removes the focused control. Let its replacement mount.
            if !active {
                DispatchQueue.main.async { if !searching { searchButtonFocused = true } }
            }
        }
        #endif
    }

    var body: some View {
        platformControls
            #if os(iOS)
            // A field that still has the keyboard takes it back after the player.
            .onChange(of: store.stream.expanded) { _, expanded in
                if expanded { editing = false }
            }
            .onChange(of: request?.wrappedValue) { _, asked in
                guard let asked else { return }
                request?.wrappedValue = nil
                open(asked)
            }
            #endif
            .onChange(of: query, initial: true) { _, query in
                if LiveTVListing.terms(text) != query {
                    text = query
                    searching = !query.isEmpty
                }
            }
            .task(id: text) {
                guard searching, LiveTVListing.terms(text) != query else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                search(text)
            }
    }

    #if os(iOS)
    private func open(_ asked: LiveTVBrowseRequest) {
        switch asked {
        case .filters:
            showingFilters = true
        case .search:
            searching = true
            editing = true
        }
    }

    private func pageTitle(_ title: LocalizedStringResource) -> some View {
        Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            .lineLimit(1).minimumScaleFactor(0.75)
            .layoutPriority(1)
    }

    @ViewBuilder private func zoneCaption(_ zone: String?) -> some View {
        if let zone {
            Text(.tvGuideZoneNamed(zone))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    #endif

    @ViewBuilder private func browseActions(spread: Bool = true) -> some View {
        Button {
            #if os(tvOS)
            presentFilters()
            #else
            showingFilters = true
            #endif
        } label: {
            HStack(spacing: 6) {
                Image(systemName: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease")
                Text(verbatim: store.filterSummary(locale: locale)).lineLimit(1)
                    #if os(tvOS)
                    .minimumScaleFactor(0.8)
                    #endif
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
            .font(.subheadline.weight(.semibold))
            #if os(iOS)
            .padding(.horizontal, 13)
            .frame(minHeight: 36)
            .background(.quaternary, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            #endif
        }
        .accessibilityHint(Text(.tvGuideFilterLabel))
        if spread { Spacer(minLength: 0) }
        Button {
            searching = true
            #if os(iOS)
            editing = true
            #endif
        } label: {
            #if os(tvOS)
            Label(AppLanguage.string(.searchTitle, locale: locale), systemImage: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
            #else
            Image(systemName: "magnifyingglass").font(.body.weight(.semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
            #endif
        }
        #if os(tvOS)
        .focused($searchButtonFocused)
        #endif
        .accessibilityLabel(Text(.searchTitle))
    }
}

struct LiveTVPageEnd: View {
    let store: LiveTVStore
    let view: LiveTVGuideViewChoice
    let count: Int
    /// Set where it stands above the rows, for the ones before them.
    var earlier: LiveTVRowPlace?

    /// Below the rows, a lazy list makes this only when it is reached.
    private var isReached: Bool { earlier?.reachesEarlierRows ?? true }

    var body: some View {
        if store.moreFailed.contains(view) {
            Button(.commonRetry) { store.loadMore(view, retry: true, earlier: earlier != nil) }
                .padding()
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 56)
                .task(id: isReached ? count : nil) {
                    guard isReached else { return }
                    // A list that opens further down passes its top on the way.
                    if earlier != nil { do { try await Task.sleep(for: .milliseconds(300)) } catch { return } }
                    store.loadMore(view, earlier: earlier != nil)
                }
        }
    }
}

#if os(iOS)
struct LiveTVNoMatches: View {
    let store: LiveTVStore
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(.secondary)
            Text(store.emptySearchTitle).font(.headline).multilineTextAlignment(.center)
            let hasQuery = !store.listing.search.isEmpty
            Button(hasQuery ? LocalizedStringResource.settingsSearchClear : .filtersClear) {
                if hasQuery { store.search("") } else { store.clearFilters() }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif

#endif

/// Nothing on air is of the chosen kind.
struct LiveTVNothingOfKind: View {
    let store: LiveTVStore
    @Environment(\.locale) private var locale

    var body: some View {
        let checking = store.isCheckingPrograms
        EmptyStateView(
            icon: "tv", title: AppLanguage.string(checking ? store.emptySearchTitle : .webTvTypeFilterEmptyTitle, locale: locale),
            subtitle: checking ? nil : AppLanguage.string(.webTvTypeFilterEmptyBody, locale: locale)
        ) {
            Button(.webTvTypeFilterAll) { store.setKind(nil) }.buttonStyle(.bordered)
        }
    }
}

#if !os(tvOS)
/// The kinds as a part of another menu.
struct LiveTVKindMenu: View {
    let store: LiveTVStore

    var body: some View {
        Picker(selection: Binding(get: { store.listing.kind }, set: { store.setKind($0) })) {
            Text(.webTvTypeFilterAll).tag(nil as LiveTVProgramKind?)
            ForEach(LiveTVProgramKind.allCases) { Text($0.name).tag($0 as LiveTVProgramKind?) }
        } label: { Text(.webTvTypeFilterLabel) }
        .pickerStyle(.menu)
    }
}

struct LiveTVGuideColorPicker: View {
    let store: LiveTVStore

    var body: some View {
        Picker(selection: Binding(get: { store.guideColor }, set: { store.guideColor = $0 })) {
            ForEach(LiveTVGuideColor.allCases) { Text($0.name).tag($0) }
        } label: { Text(.webTvGuideColorByLabel) }
        .pickerStyle(.menu)
    }
}
#endif

struct LiveTVElapsed: View {
    let fraction: Double
    var tint: Color = .red
    var thickness: CGFloat = 3
    /// The row behind it is highlighted in white.
    var onWhite = false

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(onWhite ? Color.black.opacity(0.2) : Color.secondary.opacity(0.22))
            Capsule().fill(tint).frame(width: proxy.size.width * min(1, max(0, fraction)))
        }
        .frame(height: thickness)
        .accessibilityHidden(true)
    }
}

/// A quiet rail of channel marks keeps the program and its time aligned.
struct LiveTVSurfRow: View {
    let item: LiveTVOnNowItem
    let now: Date
    let playing: Bool
    let format: LiveTVFormat
    var compact = false
    @Environment(\.isFocused) private var focused
    @Environment(\.dynamicTypeSize) private var typeSize

    private var ink: Color { focused ? .black : .siloOnSurface }
    private var tint: Color { focused ? .black : item.channel.liveTint }

    var body: some View {
        let card = LiveTVOnNowCard(item)
        let heading = card.isUnlisted ? AppLanguage.string(.tvGuideNoListings, locale: format.locale) : card.heading ?? AppLanguage.string(
            item.channel.isLive ? .tvPlayerLive : .tvGuideNothingScheduled, locale: format.locale
        )
        HStack(spacing: gap) {
            VStack(spacing: 5) {
                LiveTVChannelTile(channel: item.channel, size: mark)
                if let number = item.channel.number, !number.isEmpty {
                    Text(verbatim: number).monospacedDigit()
                        .font(.caption.weight(.semibold)).foregroundStyle(ink.opacity(0.65))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        // It stands under a tile that does not grow with the text.
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                }
            }
            .frame(width: mark + 6)
            VStack(alignment: .leading, spacing: compact ? 4 : 6) {
                HStack(spacing: 5) {
                    if playing { Image(systemName: "waveform").foregroundStyle(tint) }
                    if item.channel.favorite { Image(systemName: "star.fill").foregroundStyle(focused ? .black : .yellow) }
                    Text(verbatim: item.channel.name).lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    Spacer(minLength: 0)
                    if item.channel.isUnplayable {
                        Text(.tvLiveUnplayable).fontWeight(.regular).fixedSize()
                    } else if let minutes = card.minutesLeft(at: now), !typeSize.isAccessibilitySize {
                        Text(.tvProgressTimeLeft(format.duration(minutes: minutes)))
                            .monospacedDigit().fontWeight(.regular).fixedSize()
                    }
                }
                .font(channelFont)
                .foregroundStyle(ink.opacity(0.76))
                if heading != item.channel.name {
                    Text(verbatim: heading)
                        .font(titleFont).marked(card.mark(at: now)).foregroundStyle(ink.opacity(card.isUnlisted ? 0.6 : 1))
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 2).multilineTextAlignment(.leading)
                } else {
                    Text(.tvPlayerLive).font(titleFont).foregroundStyle(ink)
                }
                if let found = item.channel.matched?.upcoming {
                    Text(verbatim: format.upcoming(found, now: now))
                        .font(.caption).foregroundStyle(ink.opacity(0.76)).lineLimit(2)
                } else if !compact, let next = card.upNext, next.title != item.channel.name {
                    Text(.tvPlayerNext(AppLanguage.isolated(next.title)))
                        .font(.caption).foregroundStyle(ink.opacity(0.65)).lineLimit(1)
                }
                if let progress = card.progress(at: now) {
                    LiveTVElapsed(fraction: progress, tint: tint, thickness: thickness, onWhite: focused)
                        .padding(.top, 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, compact ? 9 : 12)
        .padding(.horizontal, gap)
        .opacity(item.channel.isUnplayable && !focused ? 0.5 : 1)
        .contentShape(Rectangle())
        .background(focused ? Color.white : (playing ? Color.white.opacity(0.12) : .clear),
                    in: RoundedRectangle(cornerRadius: 14))
    }

    #if os(tvOS)
    private var channelFont: Font { .system(size: 24, weight: .semibold) }
    private var titleFont: Font { .system(size: 31, weight: .semibold) }
    private var thickness: CGFloat { 5 }
    #else
    private var channelFont: Font { .caption.weight(.semibold) }
    private var titleFont: Font { .body.weight(.semibold) }
    private var thickness: CGFloat { 3 }
    #endif

    private var gap: CGFloat {
        #if os(tvOS)
        22
        #else
        12
        #endif
    }

    private var mark: CGFloat {
        #if os(tvOS)
        64
        #else
        compact ? 40 : 48
        #endif
    }
}

/// Keep the active video surface mounted. The picture and its subtitles
/// share the space left of the channel list, including during a program change.
struct LiveTVChannelsLayout: ViewModifier {
    let store: LiveTVStore
    let channelID: String?
    @Binding var presented: Bool
    #if os(iOS)
    var header = LiveTVBrowserHeader.full
    #endif
    @Environment(\.layoutDirection) private var direction
    let select: (LiveTVChannel) -> Void

    func body(content: Content) -> some View {
        if let channelID {
            HStack(spacing: 0) {
                content
                    .environment(\.layoutDirection, direction)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(presented)
                    .disabled(presented)
                    #if !os(tvOS)
                    .overlay {
                        if presented {
                            Color.clear.contentShape(Rectangle()).onTapGesture { presented = false }
                        }
                    }
                    #endif
                if presented {
                    browser(channelID)
                    .environment(\.layoutDirection, direction)
                    .containerRelativeFrame(.horizontal) { width, _ in
                        #if os(iOS)
                        // On iPad give the spare width to the picture and its captions.
                        min(width * 0.46, widest)
                        #else
                        width * 0.46
                        #endif
                    }
                    .background(Color(white: 0.075).ignoresSafeArea())
                }
            }
            // Keep the drawer on the physical right. The player and list
            // each retain the language's own text and focus direction.
            .environment(\.layoutDirection, .leftToRight)
            .background(Color.black.ignoresSafeArea())
            #if os(tvOS)
            // Also catch Menu while the station list is waiting for its
            // first focusable result and no child can receive the press.
            .onExitCommand(perform: presented ? { presented = false } : nil)
            #endif
        } else {
            content
        }
    }

    private func browser(_ channelID: String) -> LiveTVChannelBrowser {
        var browser = LiveTVChannelBrowser(
            store: store, channelID: channelID,
            select: { channel in
                presented = false
                select(channel)
            },
            close: { presented = false }
        )
        #if os(iOS)
        browser.headerStyle = header
        #endif
        return browser
    }

    #if os(iOS)
    /// The column with the buttons takes a part of the picture's width.
    private var widest: CGFloat {
        if case .field = header { 320 } else { 360 }
    }
    #endif
}

/// Counts a row as on screen with live channels, which can be switched on or
/// off meanwhile. It gives back only what it counted.
private struct CountedRow: ViewModifier {
    private final class Count { var isOn = false }
    let store: LiveTVStore
    let id: String
    @State private var count = Count()

    func body(content: Content) -> some View {
        content
            .onAppear {
                guard store.usesLiveGuide, !count.isOn else { return }
                count.isOn = true
                store.noteOnNowCard(id, visible: true)
            }
            .onDisappear {
                guard count.isOn else { return }
                count.isOn = false
                store.noteOnNowCard(id, visible: false)
            }
    }
}

/// One list for live and scheduled video, including a gap in the schedule.
/// On a phone in portrait it sits below the picture and stays open after a tap.
struct LiveTVChannelBrowser: View {
    let store: LiveTVStore
    let channelID: String?
    let select: (LiveTVChannel) -> Void
    var close: (() -> Void)?
    /// Shown above the list and scrolled away with it.
    var lead: AnyView?
    #if os(iOS)
    var headerStyle = LiveTVBrowserHeader.full
    @Environment(\.layoutDirection) private var direction
    #endif
    @Environment(\.locale) private var locale
    @State private var localSearch = ""
    #if !os(tvOS)
    @State private var place = LiveTVRowPlace()
    #endif
    #if os(tvOS)
    @State private var searching = false
    @State private var showingFilters = false
    @State private var preparedPagedList = false
    @State private var hasListGeometry = false
    @State private var positioned = false
    @FocusState private var focused: String?
    @State private var lastRow: String?
    /// Nothing of the kind is on. The list fills by itself later, and must not
    /// take focus from the buttons above then.
    @State private var restsEmpty = false
    @Namespace private var scope
    #endif

    private var browserItems: [LiveTVOnNowItem]? {
        #if os(tvOS)
        // The first body runs before the initial onChange. A visible row in
        // the old page can claim focus before we ask for the tuned station.
        guard !store.usesLiveGuide || preparedPagedList else { return nil }
        #endif
        return store.channelBrowserItems(search: localSearch)
    }

    var body: some View {
        VStack(spacing: isFieldOnly ? 0 : 8) {
            if lead == nil {
                header
                if !isFieldOnly { Divider() }
            }
            if let items = browserItems {
                list(items)
            } else if store.onNowLoad == .failed {
                Button(.commonRetry) { store.showOnNow() }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #if os(tvOS)
        .padding(.leading, 22)
        .focusScope(scope)
        .disabled(showingFilters)
        .onExitCommand { close?() }
        .overlay {
            if showingFilters {
                ZStack {
                    Color.black.opacity(0.65).ignoresSafeArea()
                    LiveTVFilters(store: store, close: { showingFilters = false }, selectRecent: select)
                }
            }
        }
        #elseif os(macOS)
        .padding(12)
        .onExitCommand { close?() }
        #endif
        .onChange(of: store.usesLiveGuide, initial: true) { _, paged in
            if paged {
                store.closeChannelList()
                #if os(tvOS)
                store.resumeTVListing(.onNow, at: channelID)
                #else
                store.showOnNow()
                #endif
            } else {
                store.openChannelList()
            }
            #if os(tvOS)
            preparedPagedList = paged
            #endif
        }
        #if os(tvOS)
        // Another choice is entered like a list that opens.
        .onChange(of: store.listing) { _, _ in restsEmpty = false }
        .onChange(of: store.filter) { _, _ in restsEmpty = false }
        #endif
        .onAppear { store.noteKindList(.player, onScreen: true) }
        .onDisappear {
            store.noteKindList(.player, onScreen: false)
            store.closeChannelList()
        }
    }

    private var isFieldOnly: Bool {
        #if os(iOS)
        if case .field = headerStyle { return true }
        #endif
        return false
    }

    #if os(iOS)
    @ViewBuilder private var header: some View {
        let localSearch = store.usesLiveGuide ? nil : $localSearch
        switch headerStyle {
        case .full:
            fullHeader
        case .line(let clearance):
            LiveTVBrowseBar(store: store, title: nil, localSearch: localSearch, selectRecent: select, close: close)
                .padding(.top, 8)
                // The list stands on the physical right in every language.
                .padding(direction == .rightToLeft ? .trailing : .leading, 12)
                .padding(direction == .rightToLeft ? .leading : .trailing, max(12, clearance))
        case .field(let request):
            // The title's place in the list of headings.
            Color.clear.frame(height: 1)
                .accessibilityElement()
                .accessibilityLabel(Text(.tvPlayerChannels))
                .accessibilityAddTraits(.isHeader)
            LiveTVBrowseBar(store: store, title: nil, localSearch: localSearch, selectRecent: select, request: request)
                .padding(.horizontal, 16)
        }
    }
    #else
    private var header: some View { fullHeader }
    #endif

    private var fullHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(tvOS)
            HStack(spacing: 16) {
                Text(.tvPlayerChannels).font(.siloHeadline).accessibilityAddTraits(.isHeader)
                if searching {
                    Text(verbatim: store.filterSummary(locale: locale))
                        .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: LiveTVBrowseBar.spacing) {
                LiveTVBrowseBar(onSearchChange: { searching = $0 }, store: store,
                                localSearch: store.usesLiveGuide ? nil : $localSearch,
                                presentFilters: { showingFilters = true })
                if let close { Button(.commonDone, action: close) }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .padding(.vertical, 10)
            .focusSection()
            .disabled(store.holdsUp(.onNow, focusedAt: store.onNow?.items.firstIndex { $0.id == focused }))
            #else
            HStack {
                Text(.tvPlayerChannels).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let close {
                    #if os(iOS)
                    Button(action: close) {
                        // A target of full size on a line of its old height.
                        Text(.commonDone).padding(11).contentShape(Rectangle())
                    }
                    .padding(-11)
                    #else
                    Button(.commonDone, action: close)
                    #endif
                }
            }
            #if os(macOS)
            HStack {
                Menu {
                    Button(.tvGuideAll) { store.setFilter(.all) }
                    Button { store.setFilter(.favorites) } label: {
                        Label { Text(.tvGuideFavorites) } icon: { Image(systemName: "star") }
                    }
                    ForEach(store.collections) { collection in
                        Button { store.setFilter(.collection(collection.id)) } label: { Text(verbatim: collection.name) }
                    }
                    Divider()
                    LiveTVKindMenu(store: store)
                } label: {
                    Label(store.filterSummary(locale: locale), systemImage: store.filter == .favorites ? "star.fill" : "line.3.horizontal.decrease")
                }
                .fixedSize()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    LiveTVSearchField(text: $localSearch)
                    if !localSearch.isEmpty {
                        Button { localSearch = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(Text(.filtersClear))
                    }
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(.quaternary, in: Capsule())
            }
            #else
            LiveTVBrowseBar(store: store, title: nil, localSearch: store.usesLiveGuide ? nil : $localSearch,
                            selectRecent: select)
            #endif
            #endif
        }
        .padding(.horizontal, 16)
    }

    private func list(_ items: [LiveTVOnNowItem]) -> some View {
        #if os(tvOS)
        let entryID = LiveTVListing.initialFocus(in: items, tunedID: channelID)
        #endif
        return ScrollViewReader { proxy in
            ScrollView {
                if let lead {
                    lead
                    Divider()
                    header.padding(.top, 8)
                }
                LiveTVNow(store: store) { now in
                    LazyVStack(spacing: 4) {
                        #if os(iOS)
                        if earlierRows > 0 {
                            LiveTVPageEnd(store: store, view: .onNow, count: items.count, earlier: place)
                                .id(LiveTVRowPlace.earlierRows)
                        }
                        #endif
                        ForEach(items) { item in
                            row(item, now: now)
                                #if os(tvOS)
                                .onScrollVisibilityChange(threshold: 0.5) { visible in
                                    guard visible, !positioned, !restsEmpty, !showingFilters, item.id == entryID else { return }
                                    // An offscreen lazy row cannot receive focus until scrolling mounts it.
                                    positioned = true
                                    focused = item.id
                                }
                                #else
                                .noted(in: place, as: item.id)
                                #endif
                        }
                        #if os(iOS) || os(tvOS)
                        if store.usesLiveGuide, let page = store.onNow, page.hasMoreChannels {
                            LiveTVPageEnd(store: store, view: .onNow, count: page.items.count)
                        }
                        #endif
                        if items.isEmpty, store.isEmptyOfKind, localSearch.isEmpty {
                            LiveTVNothingOfKind(store: store).padding(.vertical, 24)
                        } else if items.isEmpty {
                            Text(store.emptySearchTitle).font(.headline).multilineTextAlignment(.center).padding()
                            let query = store.usesLiveGuide ? store.listing.search : localSearch
                            Button(query.isEmpty ? LocalizedStringResource.filtersClear : .settingsSearchClear) {
                                if query.isEmpty {
                                    store.clearFilters()
                                } else if store.usesLiveGuide {
                                    store.search("")
                                } else {
                                    localSearch = ""
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    #if !os(tvOS)
                    .scrollTargetLayout()
                    #endif
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
            #if !os(tvOS)
            .keepsRows(place, of: store)
            #endif
            #if os(tvOS)
            .focusSection()
            .defaultFocus($focused, entryID, priority: .userInitiated)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.containerSize.height > 0 && geometry.contentSize.height > 0
            } action: { _, ready in
                hasListGeometry = ready
            }
            .task(id: hasListGeometry ? entryID : nil) {
                guard hasListGeometry, !positioned, !showingFilters, let entryID else { return }
                proxy.scrollTo(entryID, anchor: .center)
            }
            .onChange(of: focused) { _, id in
                store.loadEarlierRows(.onNow, focusedAt: items.firstIndex { $0.id == id })
                // A row that left the list took focus with it. The viewer did not.
                if id != nil || items.contains(where: { $0.id == lastRow }) { lastRow = id }
            }
            .onChange(of: items.isEmpty && store.listing.kind != nil && !store.isCheckingPrograms, initial: true) { _, isEmpty in
                if isEmpty { restsEmpty = true }
            }
            // Rows of one kind come and go. Focus stays on its row, or goes to
            // the one that took its place.
            .onChange(of: items.map(\.id)) { before, now in
                guard store.listing.kind != nil, let lastRow, let old = before.firstIndex(of: lastRow) else { return }
                if let new = now.firstIndex(of: lastRow) {
                    if new != old { proxy.scrollTo(lastRow) }
                } else if !now.isEmpty {
                    focused = now[min(old, now.count - 1)]
                }
            }
            // A read of the rows below keeps one for the rows above from going out.
            .onChange(of: store.loadingMore) { _, _ in
                store.loadEarlierRows(.onNow, focusedAt: items.firstIndex { $0.id == focused }, retry: false)
            }
            // A short list is complete while the drawer still opens. tvOS can
            // then drop the claim and settle on the filter button above.
            .task(id: positioned) {
                for _ in 0..<4 where positioned && focused == nil {
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, !showingFilters else { return }
                    if focused == nil { focused = entryID }
                }
            }
            #else
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
            // Another search or filter makes another list, and a list that is
            // opened anew goes to the channel playing.
            .onAppear { show(items, with: proxy, anchor: .center) }
            .onChange(of: localSearch) { show(items, with: proxy, anchor: .center) }
            .onChange(of: store.onNowRows) { before, now in
                if before.openings != now.openings {
                    show(items, with: proxy, anchor: .center)
                } else {
                    place.hold(items.map(\.id), with: proxy)
                }
            }
            // Another channel plays. Its row moves into view only if it is not.
            .onChange(of: channelID) { _, id in
                if let id, !place.shows(id) { show(items, with: proxy) }
            }
            #endif
        }
    }

    #if !os(tvOS)
    private func show(_ items: [LiveTVOnNowItem], with proxy: ScrollViewProxy, anchor: UnitPoint? = nil) {
        guard lead == nil, let channelID, items.contains(where: { $0.id == channelID }) else { return }
        proxy.scrollTo(channelID, anchor: anchor)
    }
    #endif
    #if os(iOS)
    private var earlierRows: Int { store.usesLiveGuide ? store.onNow?.startOffset ?? 0 : 0 }
    #endif

    private func row(_ item: LiveTVOnNowItem, now: Date) -> some View {
        let playing = item.id == channelID
        return Button { select(item.channel) } label: {
            LiveTVSurfRow(item: item, now: now, playing: playing, format: store.format(locale: locale), compact: true)
        }
        #if os(tvOS)
        .buttonStyle(.siloFlat)
        .focused($focused, equals: item.id)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(playing ? .isSelected : [])
        .onAppear {
            guard store.usesLiveGuide else { return }
            if store.onNow?.items.suffix(6).contains(where: { $0.id == item.id }) == true { store.loadMore(.onNow) }
        }
        .modifier(CountedRow(store: store, id: item.id))
    }
}
