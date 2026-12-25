import SwiftUI

enum WatchPartyPickerPurpose {
    case select, suggest
}

private struct WatchPartyMediaChoice: Hashable {
    let contentId: String
    let type: String
    let title: String
    /// D44: sent to the server as the suggestion's subtitle, so it stays English.
    var subtitle: String?
    /// `subtitle` as this page shows it.
    var shownSubtitle: String?
    var posterURL: String?
    var posterThumbhash: String?
    var backdropURL: String?
    var backdropThumbhash: String?
    var overview: String?
    var facts: [String] = []
    /// Set when `backdropURL` may be this episode's still and `overview` is
    /// its description, so spoiler protection can hide them on this page.
    private(set) var posterIsEpisodeStill: Bool?
    private(set) var backdropIsEpisodeStill: Bool?
    private(set) var episodeWatchState: EpisodeWatchState?
    /// An episode's series backdrop, which the lobby shows for the episode.
    private var seriesBackdropURL: String?
    /// The lobby hero's wording differs from this page's: an episode leads
    /// with its own title and puts the series and code underneath.
    private var lobbyTitle: String?
    private var lobbySubtitle: String?
    private var year: Int?
    private var runtimeMinutes: Int?
    /// The series to browse from here. Nil when the choice came from the
    /// series' own episode list, where Back already returns to it.
    private(set) var seriesLink: BrowseItem?
    /// Opens the series page on this episode's season.
    private(set) var seasonNumber: Int?

    /// Handed to the session so the lobby lays out before the room confirms.
    var lobbyPreview: WatchPartySelectedItem {
        WatchPartySelectedItem(previewContentId: contentId, type: type, title: lobbyTitle ?? title,
                               subtitle: lobbySubtitle, posterUrl: posterURL, posterThumbhash: posterThumbhash,
                               backdropUrl: backdropURL, backdropThumbhash: backdropThumbhash,
                               year: year, runtimeMinutes: runtimeMinutes, overview: overview,
                               posterIsEpisodeStill: posterIsEpisodeStill,
                               backdropIsEpisodeStill: backdropIsEpisodeStill,
                               standInBackdropUrl: seriesBackdropURL,
                               episodeWatchState: episodeWatchState)
    }

    init(item: BrowseItem) {
        contentId = item.contentId
        type = item.type
        title = item.title
        subtitle = nil
        shownSubtitle = nil
        posterURL = item.posterUrl
        posterIsEpisodeStill = item.posterIsEpisodeStill
        posterThumbhash = item.posterThumbhash
        backdropURL = item.backdropUrl
        backdropIsEpisodeStill = item.backdropIsEpisodeStill
        seriesBackdropURL = item.seriesBackdropUrl
        episodeWatchState = item.isEpisodeItem ? EpisodeWatchState(browseItem: item) : nil
        backdropThumbhash = item.backdropThumbhash
        overview = item.overview
        facts = item.watchPartyFacts
        year = item.year
        runtimeMinutes = item.runtime
    }

    init(series: BrowseItem, episode: EpisodeListItem) {
        contentId = episode.contentId
        type = "episode"
        title = series.title
        // A multi-episode row keeps its first episode's title beside the
        // range code ("S1·E4–E5 · Title").
        subtitle = Self.sentEpisodeLine(season: episode.seasonNumber, episode: episode.episodeNumber,
                                        end: episode.episodeNumberEnd, labels: series.episodeLabels,
                                        airDate: episode.airDate, title: episode.title)
        shownSubtitle = Self.episodeLine(season: episode.seasonNumber, episode: episode.episodeNumber,
                                         end: episode.episodeNumberEnd, labels: series.episodeLabels,
                                         airDate: episode.airDate, title: episode.title)
        posterURL = series.posterUrl
        posterIsEpisodeStill = false
        posterThumbhash = series.posterThumbhash
        backdropURL = episode.stillUrl ?? series.backdropUrl
        backdropThumbhash = episode.stillUrl != nil ? episode.stillThumbhash : series.backdropThumbhash
        overview = episode.overview
        backdropIsEpisodeStill = episode.stillUrl != nil ? episode.stillIsEpisodeStill : false
        seriesBackdropURL = series.backdropUrl
        episodeWatchState = EpisodeWatchState(episode.userData)
        if let runtime = MediaTextFormatting.runtime(minutes: episode.runtime) { facts = [runtime] }
        lobbyTitle = episode.title ?? AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode.episodeNumber)))
        lobbySubtitle = Self.lobbyLine(series: series.title, season: episode.seasonNumber, episode: episode.episodeNumber,
                                       end: episode.episodeNumberEnd, labels: series.episodeLabels, airDate: episode.airDate)
        runtimeMinutes = episode.runtime
    }

    /// A resume-row episode. Home rows carry the series poster and the
    /// episode's backdrop, so the confirmation keeps portrait art.
    init(episode item: SectionItem) {
        contentId = item.contentId
        type = "episode"
        title = item.seriesTitle ?? item.title
        if let season = item.seasonNumber, let episode = item.episodeNumber {
            subtitle = Self.sentEpisodeLine(season: season, episode: episode, labels: item.episodeLabels,
                                            airDate: item.airDate, title: item.seriesTitle != nil ? item.title : nil)
            shownSubtitle = Self.episodeLine(season: season, episode: episode, labels: item.episodeLabels,
                                             airDate: item.airDate, title: item.seriesTitle != nil ? item.title : nil)
        } else {
            subtitle = item.seriesTitle != nil ? item.title : nil
            shownSubtitle = subtitle
        }
        posterURL = item.posterUrl
        posterIsEpisodeStill = item.posterIsEpisodeStill
        posterThumbhash = item.posterThumbhash
        backdropURL = item.backdropUrl
        backdropThumbhash = item.backdropThumbhash
        overview = item.overview
        backdropIsEpisodeStill = item.backdropIsEpisodeStill
        seriesBackdropURL = item.seriesBackdropUrl
        episodeWatchState = EpisodeWatchState(sectionItem: item)
        if let runtime = MediaTextFormatting.runtime(minutes: item.runtime) { facts = [runtime] }
        lobbyTitle = item.title
        seasonNumber = item.seasonNumber
        if let seriesId = item.seriesId, !seriesId.isEmpty {
            // The series page and its episodes reuse this artwork, so leave
            // out anything the server marks as this episode's still.
            let posterIsStill = item.posterIsEpisodeStill == true
            let backdropIsStill = item.backdropIsEpisodeStill == true
            seriesLink = BrowseItem(seriesId: seriesId, title: item.seriesTitle ?? item.title,
                                    posterUrl: posterIsStill ? nil : item.posterUrl,
                                    posterThumbhash: posterIsStill ? nil : item.posterThumbhash,
                                    backdropUrl: backdropIsStill ? nil : item.backdropUrl,
                                    backdropThumbhash: backdropIsStill ? nil : item.backdropThumbhash,
                                    episodeLabels: item.episodeLabels)
        }
        if let seriesTitle = item.seriesTitle, let season = item.seasonNumber, let episode = item.episodeNumber {
            lobbySubtitle = Self.lobbyLine(series: seriesTitle, season: season, episode: episode,
                                           labels: item.episodeLabels, airDate: item.airDate)
        } else {
            lobbySubtitle = item.seriesTitle
        }
        runtimeMinutes = item.runtime
    }

    init(series: BrowseItem, nextUp: WatchPartyPickerNextUp) {
        contentId = nextUp.contentId
        type = "episode"
        title = series.title
        // The party's next-up carries no air date, so it keeps the numbers.
        subtitle = Self.sentEpisodeLine(season: nextUp.seasonNumber, episode: nextUp.episodeNumber,
                                        labels: nil, airDate: nil, title: nextUp.title)
        shownSubtitle = Self.episodeLine(season: nextUp.seasonNumber, episode: nextUp.episodeNumber,
                                         labels: nil, airDate: nil, title: nextUp.title)
        posterURL = series.posterUrl
        posterIsEpisodeStill = false
        posterThumbhash = series.posterThumbhash
        backdropURL = series.backdropUrl
        backdropThumbhash = series.backdropThumbhash
        backdropIsEpisodeStill = false
        lobbyTitle = nextUp.title ?? AppLanguage.string(.detailEpisode(LocaleFormat.integer(nextUp.episodeNumber)))
        lobbySubtitle = Self.lobbyLine(series: series.title, season: nextUp.seasonNumber, episode: nextUp.episodeNumber,
                                       labels: nil, airDate: nil)
        seriesLink = series
        seasonNumber = nextUp.seasonNumber
    }

    /// "S1 · E2 · Title" on this page, or "Nov 20, 2026 · Title" for a
    /// date-labeled series (sports).
    private static func episodeLine(season: Int, episode: Int, end: Int? = nil, labels: String?, airDate: String?,
                                    title: String?) -> String {
        EpisodeLabel.text(season: season, episode: episode, end: end, style: .watchPartyLine, labels: labels, airDate: airDate)
            + (title.map { " · \(AppLanguage.isolated($0))" } ?? "")
    }

    /// `episodeLine` as the party is sent it: in English (D44).
    private static func sentEpisodeLine(season: Int, episode: Int, end: Int? = nil, labels: String?, airDate: String?,
                                        title: String?) -> String {
        AppLanguage.inEnglish {
            EpisodeLabel.text(season: season, episode: episode, end: end, style: .caption, labels: labels, airDate: airDate)
        } + (title.map { " · \($0)" } ?? "")
    }

    /// "Series · S1:E2" under the episode's title in the lobby, or
    /// "Series · Nov 20, 2026" for a date-labeled series.
    private static func lobbyLine(series: String, season: Int, episode: Int, end: Int? = nil, labels: String?,
                                  airDate: String?) -> String {
        "\(AppLanguage.isolated(series)) · "
            + EpisodeLabel.text(season: season, episode: episode, end: end, style: .watchParty, labels: labels, airDate: airDate)
    }
}

private extension BrowseItem {
    /// A series row built from what an episode card already carries, enough
    /// for the episode picker, which loads the seasons itself. The card's
    /// `episodeLabels` keep a date-labeled league's episodes named by date.
    init(seriesId: String, title: String, posterUrl: String?, posterThumbhash: String?,
         backdropUrl: String?, backdropThumbhash: String?, episodeLabels: String?) {
        self.init(
            contentId: seriesId, type: "series", title: title,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            itemSource: nil, positionSeconds: nil, durationSeconds: nil, progressUpdatedAt: nil,
            episodeLabels: episodeLabels,
            year: nil, genres: nil, contentRating: nil,
            advisoryAge: nil, advisorySource: nil, status: nil,
            ratingImdb: nil, ratingTmdb: nil, ratingRtCritic: nil, ratingRtAudience: nil,
            runtime: nil, originalLanguage: nil, studios: nil, networks: nil,
            showStatus: nil, overview: nil,
            posterUrl: posterUrl, posterThumbhash: posterThumbhash,
            backdropUrl: backdropUrl, backdropThumbhash: backdropThumbhash,
            addedAt: nil, releaseDate: nil, lastAirDate: nil,
            userState: nil, overlaySummary: nil
        )
    }
}

private enum WatchPartyPickerDestination: Hashable {
    case series(BrowseItem)
    case choice(WatchPartyMediaChoice, personal: Bool? = nil)
    case search
}

private extension BrowseItem {
    /// "2021 · 2h 35m · PG-13" for the picker hero.
    var watchPartyFacts: [String] {
        var facts: [String] = []
        if let year, year > 0 { facts.append(LocaleFormat.integer(year)) }
        if let runtimeText = MediaTextFormatting.runtime(minutes: runtime) { facts.append(runtimeText) }
        if let contentRating, !contentRating.isEmpty { facts.append(contentRating) }
        if let genres, let first = genres.first { facts.append(first) }
        return facts
    }
}

struct WatchPartyMediaPicker: View {
    let session: WatchPartySession
    var purpose: WatchPartyPickerPurpose = .select
    @Environment(\.dismiss) private var dismiss
    /// The app language, so a switch re-renders the title.
    @Environment(\.locale) private var locale
    /// Recently added movies.
    @State private var items: [BrowseItem] = []
    @State private var continuation: APIv2CatalogContinuation?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var loadID = UUID()
    /// Set when a full load lands, so the page keeps its shelves when a
    /// pushed page pops and SwiftUI restarts `.task`.
    @State private var hasLoadedShelves = false
    @State private var destination: WatchPartyPickerDestination?
    /// Watchlist fallback for servers without the picker capability.
    @State private var watchlistItems: [BrowseItem] = []
    /// Discovery rows borrowed from Home (trending, curated…), personal rows removed.
    @State private var homeSections: [ResolvedSection] = []
    @State private var recentSeries: [BrowseItem] = []
    @State private var resumeItems: [SectionItem] = []
    @State private var savingVisibility = false
    @State private var failedChange: WatchPartyVisibilityChange?
    @State private var undoItem: WatchPartyVisibilityChange?
    #if os(tvOS)
    private enum ChromeFocus: Hashable { case search, close, undo }
    /// Chrome-icon geometry copied from the top bar so the strip reads as
    /// the same bar Home sits under.
    private static let chromeIconSize: CGFloat = 27
    @FocusState private var chromeFocus: ChromeFocus?
    @State private var feedFocusRequest = 0
    #else
    @State private var search = SearchViewModel()
    @State private var uiCustomization = UICustomizationPreferences.shared
    @State private var searchGridWidth: CGFloat = 0
    #endif

    private var loading: Bool { isLoading || session.isLoadingPicker }
    private var title: LocalizedStringResource { purpose == .suggest ? .watchPartyPickerSuggest : .watchPartyPickerSelect }

    var body: some View {
        content
            .environment(\.watchPartyCardRemoval, hideAction)
            .navigationDestination(item: $destination) { destination in
                switch destination {
                case .series(let item):
                    WatchPartyEpisodePicker(session: session, purpose: purpose, series: item, onComplete: { dismiss() })
                case .choice(let choice, let personal):
                    WatchPartyMediaChoiceView(session: session, purpose: purpose, choice: choice, onComplete: { dismiss() },
                                              onHide: personal.flatMap { hideAction(choice.contentId, personal: $0) })
                case .search:
                    #if os(tvOS)
                    WatchPartySearchPage(purpose: purpose) { open($0) }
                    #else
                    EmptyView()
                    #endif
                }
            }
            // The shelves load once per open. A re-keyed task would cancel the
            // in-flight picker read and the session's single-flight guard
            // would then drop the retry. Popping a pushed page restarts this
            // task; it reloads only when the shelves aren't current.
            .task { if !shelvesAreCurrent { await loadShelves(reset: true) } }
            .onChange(of: session.pickerScope) { _, _ in
                failedChange = nil
                undoItem = nil
            }
            .onChange(of: recoveredChange) { _, change in
                if let change { finishVisibility(change) }
            }
            .alert(Text(.watchPartyTitle), isPresented: Binding(
                get: { failedChange != nil }, set: { if !$0 { failedChange = nil } }
            ), presenting: failedChange) { change in
                Button(.shellErrorViewTryAgain) { applyVisibility(change) }
                Button(.commonCancel, role: .cancel) { }
            } message: { _ in Text(.shellErrorGeneric) }
    }

    /// The last load landed, and the group picks it read are still there:
    /// a rejoin clears them, and capabilities can arrive after the load.
    private var shelvesAreCurrent: Bool {
        hasLoadedShelves && (session.capabilities?.picker != true || session.picker != nil)
    }

    @ViewBuilder
    private var content: some View {
        #if os(tvOS)
        tvBody
        #else
        phoneBody
        #endif
    }

    private func hideAction(_ contentId: String, personal: Bool) -> (() -> Void)? {
        guard session.hasUpgrades, let picker = session.picker else { return nil }
        if personal && !resumeItems.contains(where: { $0.contentId == contentId }) { return nil }
        let visible = WatchPartyVisibilityChange(id: contentId, personal: personal, hidden: false)
        guard visible.matches(picker) else { return nil }
        return { applyVisibility(.init(id: contentId, personal: personal, hidden: true)) }
    }

    private func applyVisibility(_ change: WatchPartyVisibilityChange) {
        guard !savingVisibility, let scope = session.pickerScope else { return }
        savingVisibility = true
        Task {
            defer { savingVisibility = false }
            guard scope == session.pickerScope else { return }
            let saved = await session.setVisibility(change)
            guard scope == session.pickerScope else { return }
            guard saved else {
                failedChange = change
                return
            }
            finishVisibility(change)
        }
    }

    private var recoveredChange: WatchPartyVisibilityChange? {
        guard let failedChange, let picker = session.picker, failedChange.matches(picker) else { return nil }
        return failedChange
    }

    private func finishVisibility(_ change: WatchPartyVisibilityChange) {
        failedChange = nil
        if change.hidden {
            undoItem = .init(id: change.id, personal: change.personal, hidden: false)
            destination = nil
        } else {
            undoItem = nil
        }
    }

    @ViewBuilder
    private var undoAction: some View {
        if let undoItem {
            Button { applyVisibility(undoItem) } label: {
                Label(.watchPartyNextUndo, systemImage: "arrow.uturn.backward")
            }
            .accessibilityHint(.watchPartyNextHidden)
            #if os(tvOS)
            .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
            .focused($chromeFocus, equals: .undo)
            #endif
        }
    }

    // MARK: - Shelves

    private static let togetherSectionID = "watchParty.together"
    private static let resumeSectionID = "watchParty.resume"
    private static let watchlistSectionID = "watchParty.watchlist"
    private static let recentMoviesSectionID = "watchParty.recentMovies"
    private static let recentSeriesSectionID = "watchParty.recentSeries"
    /// Home rows the shelf skips, mirroring the web picker: personal rows are
    /// covered by the together rows or would leak one member's history, and
    /// per-library recently-added rows are replaced by the shelf's own.
    private static let skippedHomeSectionTypes: Set<String> = [
        "recently_added", "recently_released", "new_to_library", "continue_watching", "in_progress", "next_up",
        "next_in_series", "watchlist", "favorites", "profile_activity_feed", "because_you_watched",
        "recommended_for_you", "similar_users_liked", "taste_match", "forgotten_favorites",
    ]
    private static let maxHomeSections = 4

    /// Home-style shelves: group picks first, then everyone's watchlists,
    /// then discovery rows and the newest library additions. Empty shelves
    /// are omitted, as on Home.
    private var sections: [ResolvedSection] {
        var sections: [ResolvedSection] = []
        if session.capabilities?.picker == true, let picker = session.picker {
            let together = picker.together.filter { isPlayable($0.item) }.map { entry in
                SectionItem(browseItem: entry.item,
                            positionSeconds: entry.resumePositionSeconds ?? entry.members.compactMap(\.positionSeconds).max(),
                            durationSeconds: entry.item.durationSeconds ?? entry.members.compactMap(\.durationSeconds).max() ?? entry.item.runtime.map { Double($0) * 60 })
            }
            if !together.isEmpty {
                sections.append(section(Self.togetherSectionID, type: "watch_party_together", title: AppLanguage.string(.watchPartyPickerContinueTogether), items: together))
            }
        }
        let privatePicks = resumeItems.filter { item in
            session.picker?.hiddenPersonal?.contains(item.contentId) != true &&
            sections.first?.items.contains(where: {
                $0.contentId == item.contentId && ($0.positionSeconds ?? 0) == (item.positionSeconds ?? 0)
            }) != true
        }
        if !privatePicks.isEmpty {
            sections.append(section(Self.resumeSectionID, type: "continue_watching", title: AppLanguage.string(.homeSectionContinueWatching), items: privatePicks))
        }
        if session.capabilities?.picker == true, let picker = session.picker {
            let watchlist = picker.watchlistUnion.filter { isPlayable($0.item) }.map { SectionItem(browseItem: $0.item) }
            if !watchlist.isEmpty {
                sections.append(section(Self.watchlistSectionID, type: "watch_party_watchlist",
                                        title: AppLanguage.string(.watchPartyPickerWatchlists), items: watchlist))
            }
        } else if !watchlistItems.isEmpty {
            sections.append(section(Self.watchlistSectionID, type: "watch_party_watchlist", title: AppLanguage.string(.watchPartyPickerWatchlists),
                                    items: watchlistItems.filter(isPlayable).map { SectionItem(browseItem: $0) }))
        }
        sections.append(contentsOf: homeSections)
        let movies = items.filter(isPlayable).map { SectionItem(browseItem: $0) }
        if !movies.isEmpty {
            sections.append(section(Self.recentMoviesSectionID, type: "watch_party_recent_movies", title: AppLanguage.string(.watchPartyPickerRecentMovies), items: movies))
        }
        let series = recentSeries.filter(isPlayable).map { SectionItem(browseItem: $0) }
        if !series.isEmpty {
            sections.append(section(Self.recentSeriesSectionID, type: "watch_party_recent_series", title: AppLanguage.string(.watchPartyPickerRecentSeries), items: series))
        }
        return sections
    }

    private func section(_ id: String, type: String, title: String, items: [SectionItem]) -> ResolvedSection {
        ResolvedSection(id: id, sectionType: type, title: title, featured: false, itemLimit: nil,
                        totalCount: items.count, isCustom: nil, customized: nil, items: items)
    }

    private func isPlayable(_ item: BrowseItem) -> Bool {
        SiloMediaType.isSeries(item.type) || WatchPartyLobbyPolicy.canResume(item.type)
    }

    private func browseItem(for contentId: String) -> BrowseItem? {
        if let hit = items.first(where: { $0.contentId == contentId }) { return hit }
        if let hit = recentSeries.first(where: { $0.contentId == contentId }) { return hit }
        if let hit = watchlistItems.first(where: { $0.contentId == contentId }) { return hit }
        return session.picker?.together.first { $0.item.contentId == contentId }?.item
            ?? session.picker?.watchlistUnion.first { $0.item.contentId == contentId }?.item
    }

    /// Home rows come as `SectionItem`; lift one into a `BrowseItem` with
    /// `BrowseItem(sectionItem:)` so the confirmation page has facts and art.
    /// A resume episode goes straight to its confirmation.
    private func openSection(_ item: SectionItem, in sectionId: String?) {
        let personal: Bool? = switch sectionId {
        case Self.resumeSectionID: true
        case Self.togetherSectionID: false
        default: nil
        }
        if SiloMediaType.isEpisode(item.type) {
            destination = .choice(WatchPartyMediaChoice(episode: item), personal: personal)
        } else if personal != nil, !SiloMediaType.isSeries(item.type) {
            destination = .choice(WatchPartyMediaChoice(item: BrowseItem(sectionItem: item)), personal: personal)
        } else if let browse = browseItem(for: item.contentId) {
            open(browse)
        } else {
            open(BrowseItem(sectionItem: item))
        }
    }

    // MARK: - tvOS

    #if os(tvOS)
    /// The Skyline feed owns the hero and the rows. A slim chrome strip on top
    /// carries the purpose, search, and Close; Up from the first row hands
    /// focus to it, exactly as Home hands focus to the top bar.
    private var tvBody: some View {
        let shelves = sections
        return ZStack(alignment: .top) {
            Color.siloBackground.ignoresSafeArea()
            if shelves.isEmpty {
                tvEmptyState
            } else {
                TVSkylineSectionFeed(
                    sections: shelves,
                    focusRequest: feedFocusRequest,
                    isTopMenuFocused: chromeHasFocus,
                    onTopMenuFocusRequest: { chromeFocus = .search },
                    onItemTap: { _, item, _ in
                        // A shared and a private pick may have the same ID.
                        // The shared card wins only at the same position.
                        let source = shelves.first { $0.items.contains(item) }
                        openSection(item, in: source?.id)
                    }
                )
            }
            tvChrome
        }
        // Mirror the tab shell: it ignores the safe area on both the outer
        // stack and the root inside the navigation stack, so Skyline rows see
        // no horizontal inset. With an inset the row's rest offset includes it
        // while focus-scrolls do not, so the strip drifts as focus leaves.
        .ignoresSafeArea(edges: [.top, .horizontal])
        .toolbar(.hidden, for: .navigationBar)
        .onExitCommand { dismiss() }
        // Claim focus only on first entry. A late row must not move a viewer
        // who has already started browsing.
        .onAppear { if chromeFocus == nil, !shelvesAreCurrent { feedFocusRequest += 1 } }
        .onChange(of: chromeFocus) { _, focus in
            if focus == nil { feedFocusRequest += 1 }
        }
        .onChange(of: shelves.map(\.id)) { previous, ids in
            if previous.isEmpty, !ids.isEmpty, chromeFocus == nil { feedFocusRequest += 1 }
        }
    }

    private var chromeHasFocus: Bool { chromeFocus != nil }

    /// The strip mirrors the app's top bar: same inset, same height, same
    /// capsule icons. Left is the page name; right is Search and Close.
    private var tvChrome: some View {
        HStack(spacing: SiloTheme.Skyline.tabSpacing) {
            Text(title)
                .font(.system(size: SiloTheme.Skyline.tabLabelSize, weight: .semibold))
                .foregroundStyle(Color.white)
            Spacer()
            undoAction
            chromeIcon("magnifyingglass", label: .watchPartyPickerSearch, id: .search) { destination = .search }
            chromeIcon("xmark", label: .watchPartyPickerClose, id: .close) { dismiss() }
        }
        .frame(height: SiloTheme.Skyline.barHeight)
        .padding(.horizontal, SiloTheme.Skyline.safeAreaX)
        .padding(.top, SiloTheme.Skyline.barTopInset)
        .focusSection()
    }

    private func chromeIcon(_ systemName: String, label: LocalizedStringResource, id: ChromeFocus, action: @escaping () -> Void) -> some View {
        let isFocused = chromeFocus == id
        return Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: Self.chromeIconSize, weight: .semibold))
                .foregroundStyle(isFocused ? Color.siloBackground : .white.opacity(0.62))
                .frame(width: SiloTheme.Skyline.barIconSize, height: SiloTheme.Skyline.barIconSize)
                .background(Capsule().fill(isFocused ? Color.white : .clear))
                .focusEffectDisabled()
                .animation(SiloTheme.springAnimation, value: isFocused)
        }
        .buttonStyle(.siloFlat)
        .focused($chromeFocus, equals: id)
        .accessibilityLabel(label)
    }

    private var tvEmptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            if loading {
                ProgressView().tint(Color.siloSecondaryText)
            } else {
                EmptyStateView(icon: "film.stack", title: AppLanguage.string(.watchPartyPickerEmptyTitle),
                               subtitle: AppLanguage.string(.watchPartyPickerEmptyBody))
                if let message = errorMessage ?? session.errorMessage {
                    WatchPartyBanner(message: message, tone: .warning)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, WatchPartyMetrics.pageInset)
        .onAppear { if chromeFocus == nil { chromeFocus = .search } }
    }
    #endif

    // MARK: - iOS

    #if !os(tvOS)
    private var isSearching: Bool {
        !search.query.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var phoneBody: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: HomeFeedMetrics.sectionSpacing) {
                if isSearching {
                    searchResults
                } else {
                    let shelves = sections
                    if shelves.isEmpty {
                        phoneEmptyState
                    } else {
                        ForEach(shelves) { section in
                            phoneRow(section)
                                .environment(\.watchPartyCardRemoval,
                                             section.id == Self.togetherSectionID || section.id == Self.resumeSectionID ? hideAction : nil)
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.immediately)
        .siloPageBackground()
        .navigationTitle(title)
        .siloNavigationTitleDisplayMode(.large)
        .siloSearchable(text: $search.query, prompt: AppLanguage.string(.watchPartyPickerSearchHint))
        .onChange(of: search.query) { _, _ in search.onQueryChanged() }
        .onAppear { search.audiobooksEnabled = false }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { undoAction }
            ToolbarItem(placement: .cancellationAction) {
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(.watchPartyPickerClose)
            }
        }
    }

    private func phoneRow(_ section: ResolvedSection) -> some View {
        let isResume = section.id == Self.resumeSectionID
        let scale = uiCustomization.cardPresentation.posterSize.scale
        return VStack(alignment: .leading, spacing: HomeFeedMetrics.headerGap) {
            HomeSectionHeader(title: section.displayTitle(in: locale), icon: isResume ? "play.circle.fill" : nil)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: HomeFeedMetrics.cardSpacing) {
                    ForEach(section.items) { item in
                        // Home's own cards, so art, overlays and captions match it.
                        if isResume {
                            HomeStillCard(item: item, width: HomeFeedMetrics.stillWidth * scale,
                                          onTap: { openSection(item, in: section.id) })
                        } else {
                            HomePosterCard(item: item, width: HomeFeedMetrics.posterWidth * scale,
                                           showsProgress: section.id == Self.togetherSectionID,
                                           onTap: { openSection(item, in: section.id) },
                                           secondLineOverride: caption(for: item, in: section))
                        }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, HomeFeedMetrics.gutter, for: .scrollContent)
            .mediaRailScrolling()
            .scrollClipDisabled()
        }
    }

    /// Group rows say who the title belongs to; other rows keep the year.
    private func caption(for item: SectionItem, in section: ResolvedSection) -> String? {
        guard section.id == Self.togetherSectionID || section.id == Self.watchlistSectionID,
              let entry = entry(for: item.contentId), !entry.members.isEmpty else { return nil }
        if section.id == Self.togetherSectionID, let nextUp = entry.nextUp {
            return AppLanguage.string(.watchPartyPickerNextEpisode(LocaleFormat.codeNumber(nextUp.seasonNumber), LocaleFormat.codeNumber(nextUp.episodeNumber)))
        }
        return memberNames(entry.members)
    }

    @ViewBuilder
    private var phoneEmptyState: some View {
        if loading {
            ProgressView().tint(Color.siloSecondaryText)
                .frame(maxWidth: .infinity)
                .padding(.top, 120)
        } else {
            VStack(spacing: 16) {
                EmptyStateView(icon: "film.stack", title: AppLanguage.string(.watchPartyPickerEmptyTitle),
                               subtitle: AppLanguage.string(.watchPartyPickerEmptyBody))
                if let message = errorMessage ?? session.errorMessage {
                    WatchPartyBanner(message: message, tone: .warning)
                    Button { Task { await loadShelves(reset: true) } } label: { Text(.shellErrorViewTryAgain) }
                        .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, HomeFeedMetrics.gutter)
            .padding(.top, 80)
        }
    }

    private static let searchColumnCount = 3

    private var searchColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: HomeFeedMetrics.cardSpacing, alignment: .top),
              count: Self.searchColumnCount)
    }

    private var searchCardWidth: CGFloat {
        let gaps = HomeFeedMetrics.cardSpacing * CGFloat(Self.searchColumnCount - 1)
        return max(0, (searchGridWidth - gaps) / CGFloat(Self.searchColumnCount)).rounded(.down)
    }

    @ViewBuilder
    private var searchResults: some View {
        let results = search.results.filter(isPlayable)
        if let error = search.error {
            // The picker can open over a detail card's player, so Back must
            // close the picker, not fall back to the router's card rule.
            ErrorView(state: error, onRetry: { Task { await search.performSearch() } }, onGoBack: { dismiss() })
        } else if results.isEmpty {
            if search.isSearching || !search.hasSearched {
                ProgressView().tint(Color.siloSecondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 120)
            } else {
                EmptyStateView(icon: "magnifyingglass", title: AppLanguage.string(.watchPartyPickerNoResults),
                               subtitle: AppLanguage.string(.watchPartyPickerNoResultsHint))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)
            }
        } else {
            LazyVGrid(columns: searchColumns, alignment: .leading, spacing: 18) {
                ForEach(results) { item in
                    HomePosterCard(item: SectionItem(browseItem: item), width: searchCardWidth,
                                   onTap: { open(item) })
                        .onAppear {
                            if item.contentId == results.last?.contentId { Task { await search.loadMore() } }
                        }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { searchGridWidth = $0 }
            .padding(.horizontal, HomeFeedMetrics.gutter)
        }
    }
    #endif

    // MARK: - Shared

    /// Select on a "continue together" series goes straight to the group's
    /// next episode; other series open the season browser.
    private func open(_ item: BrowseItem) {
        if SiloMediaType.isSeries(item.type) {
            if let shared = session.picker?.sharedHistory?.first(where: {
                $0.item.seriesId == item.contentId
            }) {
                destination = .choice(WatchPartyMediaChoice(episode: SectionItem(browseItem: shared.item)))
            } else if let nextUp = entry(for: item.contentId)?.nextUp {
                destination = .choice(WatchPartyMediaChoice(series: item, nextUp: nextUp))
            } else {
                destination = .series(item)
            }
        } else if SiloMediaType.isEpisode(item.type) {
            destination = .choice(WatchPartyMediaChoice(episode: SectionItem(browseItem: item)))
        } else {
            destination = .choice(WatchPartyMediaChoice(item: item))
        }
    }

    private func entry(for contentId: String) -> WatchPartyPickerEntry? {
        let entries = (session.picker?.together ?? []) + (session.picker?.watchlistUnion ?? [])
        return entries.first { $0.item.contentId == contentId }
    }

    private func memberNames(_ members: [WatchPartyPickerMember]) -> String {
        members.map(\.displayName).joined(separator: ", ")
    }

    /// One pass fills every shelf: the server picker (group picks and
    /// watchlists), and the catalog for recent additions or search results.
    private func loadShelves(reset: Bool) async {
        let roomId = session.room?.roomId
        if !reset, isLoading { return }
        let requestID = UUID()
        loadID = requestID
        isLoading = true
        errorMessage = nil
        if reset { continuation = nil; items = []; hasLoadedShelves = false }
        defer { if loadID == requestID { isLoading = false } }
        // A failed picker read keeps the previous picker, so the shelves count
        // as loaded only when this read succeeded, never from `session.picker`.
        var pickerLoaded = true
        if reset {
            let usesPicker = session.capabilities?.picker == true
            let needsWatchlist = !usesPicker && watchlistItems.isEmpty
            async let picker: Bool = usesPicker ? session.refreshPicker() : true
            async let watchlist: Void = needsWatchlist ? loadWatchlistFallback(roomId: roomId) : ()
            async let home: Void = loadHomeShelves(roomId: roomId)
            async let series: Void = loadRecentSeries(roomId: roomId)
            (pickerLoaded, _, _, _) = await (picker, watchlist, home, series)
            guard !Task.isCancelled, roomId == session.room?.roomId, loadID == requestID else { return }
        }
        do {
            let auth = try await session.catalogAuth()
            let result: APIv2CatalogResult
            if !reset, let continuation {
                result = try await SiloAPI.shared.apiV2Client.nextCatalogPage(continuation)
            } else {
                result = try await SiloAPI.shared.apiV2Client.catalogPage(query: await Self.recentQuery(type: "movie"), auth: auth)
            }
            guard !Task.isCancelled, roomId == session.room?.roomId, loadID == requestID else { return }
            if reset {
                items = result.value.items
                hasLoadedShelves = pickerLoaded
            } else {
                let existing = Set(items.map(\.contentId))
                items.append(contentsOf: result.value.items.filter { !existing.contains($0.contentId) })
            }
            continuation = result.continuation
        } catch {
            guard !Task.isCancelled, roomId == session.room?.roomId, loadID == requestID else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// The picker draws these as shelves, beneath the hero on tvOS.
    private static func recentQuery(type: String) async -> APIv2CatalogQuery {
        var query = APIv2CatalogQuery()
        query.type = type
        query.limit = 24
        query.sort = CatalogSortKey.addedAt.field
        query.order = "desc"
        query.artwork = await SiloAPI.shared.artworkQuery(.shelves, slotWidthsOnly: true)
        return query
    }

    private func loadRecentSeries(roomId: String?) async {
        do {
            let auth = try await session.catalogAuth()
            let result = try await SiloAPI.shared.apiV2Client.catalogPage(query: await Self.recentQuery(type: "series"), auth: auth)
            guard !Task.isCancelled, roomId == session.room?.roomId else { return }
            recentSeries = result.value.items
        } catch {
            // The movies shelf still renders on its own.
        }
    }

    /// The first few discovery rows from Home, sharing Home's response cache
    /// so a picker opened from Home costs nothing extra.
    private func loadHomeShelves(roomId: String?) async {
        let response: SectionsResponse?
        if let cached: SectionsResponse = ResponseCache.shared.get(CacheKey.homeSections) {
            response = cached
        } else {
            response = try? await StartupContentPrefetcher.fetchHomeSections()
        }
        guard let response, !Task.isCancelled, roomId == session.room?.roomId else { return }
        var seen = Set<String>()
        resumeItems = response.sections
            .filter { ["continue_watching", "in_progress", "next_up"].contains($0.sectionType.lowercased()) }
            .flatMap(\.items)
            .filter { WatchPartyLobbyPolicy.canResume($0.type) && seen.insert($0.contentId).inserted }
        homeSections = response.sections
            .filter { !Self.skippedHomeSectionTypes.contains($0.sectionType.lowercased()) }
            .compactMap { section in
                let items = section.items.filter { SiloMediaType.isMovieLibrary($0.type) || SiloMediaType.isSeries($0.type) }
                guard !items.isEmpty else { return nil }
                return ResolvedSection(id: "watchParty.home." + section.id, sectionType: section.sectionType, title: section.title,
                                       featured: false, itemLimit: nil, totalCount: items.count, isCustom: section.isCustom,
                                       customized: section.customized, items: items,
                                       titleKey: section.titleKey, titleArgs: section.titleArgs)
            }
            .prefix(Self.maxHomeSections)
            .map { $0 }
    }

    private func loadWatchlistFallback(roomId: String?) async {
        do {
            let auth = try await session.catalogAuth()
            var catalogQuery = APIv2CatalogQuery()
            catalogQuery.type = "video"
            catalogQuery.limit = 40
            catalogQuery.source = "watchlist"
            catalogQuery.artwork = await SiloAPI.shared.artworkQuery(.shelves, slotWidthsOnly: true)
            let result = try await SiloAPI.shared.apiV2Client.catalogPage(query: catalogQuery, auth: auth)
            guard !Task.isCancelled, roomId == session.room?.roomId else { return }
            watchlistItems = result.value.items
        } catch {
            // The recent shelf still renders; the watchlist shelf is simply absent.
        }
    }
}

#if os(tvOS)
/// The app's own search: `SearchViewModel` behind the system search field
/// and `TVCatalogGrid`, as on the Search tab. Selecting a result hands the
/// item back to the picker instead of opening detail.
private struct WatchPartySearchPage: View {
    let purpose: WatchPartyPickerPurpose
    let onPick: (BrowseItem) -> Void
    @State private var viewModel = SearchViewModel()
    /// The app language, so a switch re-renders the resolved labels.
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SiloTheme.padding) {
                if viewModel.isSearching && viewModel.results.isEmpty {
                    Color.clear
                } else if let error = viewModel.error {
                    ErrorView(state: error, onRetry: { Task { await viewModel.performSearch() } }, onGoBack: { dismiss() })
                } else if viewModel.hasSearched && viewModel.results.isEmpty {
                    EmptyStateView(icon: "magnifyingglass", title: AppLanguage.string(.watchPartyPickerNoResults),
                                   subtitle: AppLanguage.string(.watchPartyPickerNoResultsBody))
                        .padding(.top, 80)
                } else if viewModel.results.isEmpty {
                    EmptyStateView(icon: "magnifyingglass",
                                   title: AppLanguage.string(purpose == .suggest ? .watchPartyPickerSuggest : .watchPartyPickerSelect),
                                   subtitle: AppLanguage.string(.searchInitialBody))
                        .padding(.top, 80)
                } else {
                    Text(.requestsSearchResultCount(count: viewModel.total, LocaleFormat.integer(viewModel.total)))
                        .font(.siloCaption)
                        .foregroundColor(.siloSecondaryText)
                    TVCatalogGrid(
                        items: viewModel.results,
                        isLoading: viewModel.isSearching,
                        hasMore: viewModel.hasMore,
                        onItemTap: onPick,
                        onNearEnd: { _ in Task { await viewModel.loadMore() } },
                        columnCount: 6,
                        cardWidth: 220,
                        prefersDefaultFocusOnFirstItem: true
                    )
                }
            }
            .padding(.horizontal, SiloTheme.padding)
            .padding(.top, SiloTheme.padding)
            .siloFormWidth(1600)
        }
        .tvCatalogGridWidthFitting()
        .safeAreaPadding(.horizontal, 110)
        .navigationTitle(.watchPartyPickerSearchPage)
        .siloNavigationTitleDisplayMode(.inline)
        .siloSearchable(text: $viewModel.query, prompt: AppLanguage.string(.watchPartyPickerSearchPromptTv))
        // Outside `.searchable`, so it also covers the keyboard and the space
        // above the results. The search screen is otherwise transparent, and
        // the party screen under this full-screen cover showed through.
        .siloPageBackground()
        .onAppear { viewModel.audiobooksEnabled = false }
        .onChange(of: viewModel.query) { _, _ in viewModel.onQueryChanged() }
    }
}
#endif

private struct WatchPartyEpisodePicker: View {
    let session: WatchPartySession
    let purpose: WatchPartyPickerPurpose
    let series: BrowseItem
    var initialSeasonNumber: Int? = nil
    /// The episode the viewer came from, when they browse its series.
    var initialEpisodeId: String? = nil
    let onComplete: () -> Void
    @State private var seasons: [Season] = []
    @State private var episodes: [EpisodeListItem] = []
    @State private var seasonHistory = WatchPartyMemberHistory()
    @State private var seasonNumber: Int?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var chosen: WatchPartyMediaChoice?
    @State private var loadedSeasonNumber: Int?
    @State private var selectionError: String?
    /// The app language, so a switch re-renders the resolved labels.
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @State private var focusedEpisodeId: String?
    @FocusState private var focusedSeasonNumber: Int?
    /// The page opens on the resume episode, as the series page opens on
    /// Play. One-shot: cleared once the viewer reaches the season row or
    /// chooses an episode, never by the rail's own focus claim.
    @State private var opensOnResumeEpisode = true
    #endif

    private var spoilers: EpisodeSpoilerSettings { EpisodeSpoilerPreferences.shared.settings }

    var body: some View {
        content
            .navigationDestination(item: $chosen) { choice in
                WatchPartyMediaChoiceView(session: session, purpose: purpose, choice: choice, onComplete: onComplete)
            }
            .task { if seasons.isEmpty { await loadSeasons() } }
            .task(id: seasonNumber) {
                if seasonNumber != loadedSeasonNumber { await loadEpisodes() }
            }
            .task(id: historyQuery) { [query = historyQuery] in
                let id = seasonHistory.begin(query)
                guard let query else { return }
                let history = await session.readMemberState(query)
                guard !Task.isCancelled else { return }
                seasonHistory.finish(history, request: id, current: historyQuery)
            }
            .alert(Text(.watchPartyTitle), isPresented: Binding(
                get: { selectionError != nil }, set: { if !$0 { selectionError = nil } }
            )) { } message: { Text(selectionError ?? "") }
    }

    /// Selecting an episode in a lobby only stages it. Keep confirmation
    /// for votes and any action that would replace live playback.
    private func pick(_ episode: EpisodeListItem) {
        let choice = WatchPartyMediaChoice(series: series, episode: episode)
        guard purpose == .select, session.room?.phase == .lobby,
              session.capabilities?.stagedSelection == true else {
            chosen = choice
            return
        }
        guard !session.isBusy else { return }
        Task {
            if await session.stageEpisode(WatchPartySelection(contentId: choice.contentId), preview: choice.lobbyPreview) {
                onComplete()
            } else {
                selectionError = session.errorMessage
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(tvOS)
        tvBody
        #else
        phoneBody
        #endif
    }

    /// The episode the viewer came from (the row whose video plays it, when it
    /// is folded into one), else their own next episode in this season, as on
    /// the series page.
    private var resumeEpisode: EpisodeListItem? {
        initialEpisodeId.flatMap { episodes.row(for: $0) } ?? episodes.preferredResumeEpisode()
    }

    // Read once for the season. Moving focus never sends a request.
    private var historyQuery: WatchPartyMemberHistory.Query? {
        session.memberHistoryQuery([resumeEpisode?.contentId].compactMap { $0 } + episodes.map(\.contentId))
    }

    private func memberSummary(for episode: EpisodeListItem) -> String? {
        guard let item = seasonHistory.value(for: historyQuery)?.items.first(where: { $0.contentId == episode.contentId }) else { return nil }
        return (session.room?.members ?? []).map { member in
            let state = item.members.first { $0.userId == member.userId && $0.profileId == member.profileId }
            return AppLanguage.isolated(member.displayName) + " · " + AppLanguage.string(watchPartyHistoryLabel(state))
        }.joined(separator: "    ")
    }

    #if os(tvOS)
    /// The hero describes the resume episode until focus reaches the rail.
    private var focusedEpisode: EpisodeListItem? {
        episodes.first { $0.contentId == focusedEpisodeId } ?? resumeEpisode
    }

    /// A focused episode's description, or the series overview before any
    /// episode has focus. A hidden description stays blank rather than
    /// falling back to the series text, so the line does not jump.
    private var focusedOverview: String {
        guard let episode = focusedEpisode else { return series.overview ?? "" }
        if spoilers.hidesOverview(for: EpisodeWatchState(episode.userData)) { return "" }
        return episode.overview ?? series.overview ?? ""
    }

    private var tvBody: some View {
        ZStack {
            WatchPartyBackdrop(url: series.backdropUrl ?? series.posterUrl,
                               thumbhash: series.backdropUrl != nil ? series.backdropThumbhash : series.posterThumbhash,
                               isPoster: series.backdropUrl == nil)
            Color.black.opacity(0.28).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                WatchPartyEyebrow(text: purpose == .suggest ? .watchPartyEyebrowSuggestEpisode : .watchPartyEyebrowChooseEpisode)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 10) {
                    Text(series.title)
                        .font(.system(size: 64, weight: .bold))
                        .tracking(-1)
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(focusedEpisode.map(episodeLine) ?? (series.year.map { LocaleFormat.integer($0, locale: locale) } ?? ""))
                        .font(.system(size: WatchPartyMetrics.body, weight: .medium))
                        .foregroundStyle(Color.siloSecondaryText)
                    if let focusedEpisode, let summary = memberSummary(for: focusedEpisode) {
                        Text(summary)
                            .font(.system(size: WatchPartyMetrics.caption, weight: .medium))
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(1)
                    }
                    Text(focusedOverview)
                        .font(.system(size: WatchPartyMetrics.body))
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(3)
                        .frame(height: WatchPartyMetrics.body * 1.3 * 3, alignment: .top)
                }
                .frame(maxWidth: 1000, alignment: .leading)
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: focusedEpisodeId)
                .padding(.bottom, 36)
                if !seasons.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 16) {
                            ForEach(seasons) { season in
                                TVSeriesModeTab(
                                    title: season.displayName(locale: locale),
                                    isSelected: seasonNumber == season.seasonNumber,
                                    rendersFocusedAppearance: focusedSeasonNumber == season.seasonNumber
                                ) {
                                    opensOnResumeEpisode = false
                                    seasonNumber = season.seasonNumber
                                }
                                .focused($focusedSeasonNumber, equals: season.seasonNumber)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                    .scrollClipDisabled()
                    .padding(.horizontal, -8)
                    .focusSection()
                    // Keep a cold season load from winning initial focus.
                    // Up remains a native move once an episode has focus.
                    .disabled(opensOnResumeEpisode && (isLoading || (!episodes.isEmpty && focusedEpisodeId == nil)))
                    .defaultFocus($focusedSeasonNumber, seasonNumber, priority: .automatic)
                    // Reaching the season row ends the opening claim for good,
                    // so moving between pills cannot re-arm it.
                    .onChange(of: focusedSeasonNumber) { _, number in
                        if number != nil { opensOnResumeEpisode = false }
                    }
                    .padding(.bottom, 24)
                }
                Group {
                    if isLoading && episodes.isEmpty && (seasons.isEmpty || opensOnResumeEpisode) {
                        // Nothing else on the page can hold focus until the
                        // seasons arrive; without an owner Menu cannot leave.
                        // It holds focus through the first episodes too, so
                        // the rail can take it from here.
                        ProgressView().tint(Color.siloSecondaryText).frame(maxWidth: .infinity)
                            .tvPageFocusOwner(focusRequest: 0, isTopMenuFocused: false,
                                              accessibilityLabel: AppLanguage.string(.watchPartyEpisodesLoading), onMoveUp: nil)
                    } else if isLoading && episodes.isEmpty {
                        ProgressView().tint(Color.siloSecondaryText).frame(maxWidth: .infinity)
                    } else if episodes.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(.watchPartyEpisodesEmpty).font(.system(size: 28, weight: .semibold)).foregroundStyle(Color.siloOnSurface)
                            if let errorMessage { WatchPartyBanner(message: errorMessage, tone: .warning) }
                            Button { Task { await loadSeasons() } } label: { Text(.watchPartyEpisodesReload) }
                                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                        }
                    } else {
                        TVEpisodeRail(
                            episodes: episodes,
                            onSelect: { id in
                                guard let episode = episodes.first(where: { $0.contentId == id }) else { return }
                                opensOnResumeEpisode = false
                                pick(episode)
                            },
                            // Leaves the claim flag alone: the claim's own write
                            // lands here, and clearing it would cancel the retries.
                            onFocusedEpisodeChange: { id in if let id { focusedEpisodeId = id } },
                            currentContentId: resumeEpisode?.contentId,
                            episodeLabels: series.episodeLabels,
                            baseCardWidth: 400,
                            cardSpacing: 36,
                            // The season term cancels pending retries in the same
                            // update that focus reaches a pill.
                            claimsFocusOnAppear: opensOnResumeEpisode && focusedSeasonNumber == nil
                        )
                        .padding(.horizontal, -WatchPartyMetrics.pageInset)
                    }
                }
                // Still, caption, and room for the focused card's lift.
                .frame(height: 400 * 9 / 16 + TVEpisodeCardCaptionMetrics.plainHeight + 72, alignment: .top)
                .focusSection()
            }
            .padding(.horizontal, WatchPartyMetrics.pageInset)
            .padding(.top, 48)
            .padding(.bottom, 40)
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    private func episodeLine(_ episode: EpisodeListItem) -> String {
        var parts = [EpisodeLabel.text(season: episode.seasonNumber, episode: episode.episodeNumber,
                                       end: episode.episodeNumberEnd, style: .watchPartyLine,
                                       labels: series.episodeLabels, airDate: episode.airDate)]
        if let title = episode.title, !title.isEmpty { parts.append(title) }
        if let runtime = MediaTextFormatting.runtime(minutes: episode.runtime) { parts.append(runtime) }
        return parts.joined(separator: " · ")
    }
    #endif

    #if !os(tvOS)
    private var phoneBody: some View {
        ScrollViewReader { proxy in
            phoneList
                .onChange(of: resumeEpisode?.contentId) { _, id in
                    guard let id else { return }
                    // Next tick, so the rows that just loaded are laid out.
                    DispatchQueue.main.async {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
        }
    }

    private var phoneList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !seasons.isEmpty {
                    PhoneSeasonChips(seasons: seasons,
                                     selected: seasons.first { $0.seasonNumber == seasonNumber },
                                     onSelect: { seasonNumber = $0.seasonNumber })
                }
                Group {
                    if isLoading && episodes.isEmpty {
                        ProgressView().tint(Color.siloSecondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                    } else if episodes.isEmpty {
                        VStack(spacing: 16) {
                            EmptyStateView(icon: "tv", title: AppLanguage.string(.watchPartyEpisodesNoneTitle),
                                           subtitle: errorMessage ?? AppLanguage.string(.watchPartyEpisodesNoneBody))
                            Button { Task { await loadSeasons() } } label: { Text(.shellErrorViewTryAgain) }
                                .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(episodes) { episode in
                                Button {
                                    pick(episode)
                                } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        episodeRow(episode)
                                        if let summary = memberSummary(for: episode) {
                                            Text(summary).font(.caption).foregroundStyle(Color.siloSecondaryText).lineLimit(2)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .id(episode.contentId)
                            }
                        }
                    }
                }
                .padding(.horizontal, SiloTheme.safePadding)
            }
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .siloPageBackground()
        .navigationTitle(series.title)
        .siloNavigationTitleDisplayMode(.large)
    }

    private static let stillWidth: CGFloat = 136

    private func episodeRow(_ episode: EpisodeListItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if let still = episode.stillUrl, !still.isEmpty {
                    AsyncImageView(url: still, thumbhash: episode.stillThumbhash,
                                   targetSize: CGSize(width: Self.stillWidth, height: Self.stillWidth * 9 / 16))
                } else {
                    Rectangle().fill(Color.siloSurfaceElevated)
                        .overlay { Image(systemName: "tv").foregroundStyle(Color.siloSecondaryText) }
                }
            }
            .episodeSpoilerBlur(spoilers.hidesImage(for: EpisodeWatchState(episode.userData), isEpisodeStill: episode.stillIsEpisodeStill))
            .frame(width: Self.stillWidth, height: Self.stillWidth * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: phoneRowTitle(episode))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(2)
                if let metadata = phoneRowMetadata(episode) {
                    Text(metadata)
                        .font(.caption)
                        .foregroundStyle(Color.siloSecondaryText)
                }
                if !spoilers.hidesOverview(for: EpisodeWatchState(episode.userData)),
                   let overview = episode.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// "2. Pilot"; a date-labeled series (sports) leads with the title alone,
    /// or the air date when untitled, since its numbers are synthetic.
    private func phoneRowTitle(_ episode: EpisodeListItem) -> String {
        if let name = EpisodeLabel.datedSeriesName(
            title: episode.title, season: episode.seasonNumber, episode: episode.episodeNumber,
            labels: series.episodeLabels, airDate: episode.airDate
        ) {
            return name
        }
        return AppLanguage.string(.watchPartyEpisodesNumbered(
            LocaleFormat.integer(episode.episodeNumber),
            episode.title ?? AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode.episodeNumber)))
        ))
    }

    /// The runtime, after the air date for a date-labeled series. A
    /// multi-episode video leads with its range code and episode count
    /// ("S1·E4–E5 · 2 episodes").
    private func phoneRowMetadata(_ episode: EpisodeListItem) -> String? {
        var parts: [String] = []
        if let count = episode.rangeCountText() {
            // A date-labeled series (sports) never shows its synthetic numbers.
            if !EpisodeLabel.isNamedByDate(labels: series.episodeLabels, airDate: episode.airDate) {
                parts.append(EpisodeLabel.code(
                    season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                    style: .dotted
                ))
            }
            parts.append(count)
        }
        if let date = EpisodeLabel.airDate(labels: series.episodeLabels, airDate: episode.airDate) {
            parts.append(date)
        }
        if let runtime = MediaTextFormatting.runtime(minutes: episode.runtime) { parts.append(runtime) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    #endif

    private func loadSeasons() async {
        let roomId = session.room?.roomId
        isLoading = true
        errorMessage = nil
        do {
            let auth = try await session.catalogAuth()
            let values = try await SiloAPI.shared.apiV2Client.catalogSeasons(
                seriesId: series.contentId, artwork: await SiloAPI.shared.artworkQuery(.seasons, slotWidthsOnly: true), auth: auth)
            guard !Task.isCancelled, roomId == session.room?.roomId else { return }
            seasons = try values.map { try Season(catalog: $0) }.sortedForDisplay()
            // A retry keeps the season being viewed; the first load opens on
            // the initial season, else where the viewer left off, as the
            // series page does.
            let target = seasons.first(where: { $0.seasonNumber == seasonNumber })
                ?? seasons.first(where: { $0.seasonNumber == initialSeasonNumber })
                ?? seasons.preferredResumeSeason()
            if seasonNumber == target?.seasonNumber { await loadEpisodes() }
            else { seasonNumber = target?.seasonNumber }
            if seasons.isEmpty { isLoading = false }
        } catch {
            guard !Task.isCancelled, roomId == session.room?.roomId else { return }
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    private func loadEpisodes() async {
        guard let seasonNumber else { return }
        let roomId = session.room?.roomId
        isLoading = true
        errorMessage = nil
        loadedSeasonNumber = nil
        episodes = []
        do {
            let auth = try await session.catalogAuth()
            let values = try await SiloAPI.shared.apiV2Client.catalogEpisodes(seriesId: series.contentId,
                seasonNumber: seasonNumber, artwork: await SiloAPI.shared.artworkQuery(.episodes, slotWidthsOnly: true), auth: auth)
            guard !Task.isCancelled, roomId == session.room?.roomId, self.seasonNumber == seasonNumber else { return }
            // In episode order, as on the series page, so the resume episode is
            // the earliest unwatched one.
            episodes = try values.map { try EpisodeListItem(catalog: $0) }
                .sorted { $0.episodeNumber < $1.episodeNumber }
            loadedSeasonNumber = seasonNumber
        } catch {
            guard !Task.isCancelled, roomId == session.room?.roomId, self.seasonNumber == seasonNumber else { return }
            errorMessage = error.localizedDescription
        }
        if self.seasonNumber == seasonNumber { isLoading = false }
    }
}

private struct WatchPartyMediaChoiceView: View {
    let session: WatchPartySession
    let purpose: WatchPartyPickerPurpose
    let choice: WatchPartyMediaChoice
    let onComplete: () -> Void
    var onHide: (() -> Void)? = nil
    @State private var browsedSeries: BrowseItem?
    @State private var choiceHistory = WatchPartyMemberHistory()
    private var historyQuery: WatchPartyMemberHistory.Query? { session.memberHistoryQuery([choice.contentId]) }
    /// The app language, so a switch re-renders the resolved labels.
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @FocusState private var confirmFocused: Bool
    #endif

    private var posterWidth: CGFloat {
        #if os(tvOS)
        260
        #else
        120
        #endif
    }

    private var spoilers: EpisodeSpoilerSettings { EpisodeSpoilerPreferences.shared.settings }

    private var hidesStill: Bool {
        guard let state = choice.episodeWatchState else { return false }
        let provenance = choice.backdropURL?.isEmpty == false ? choice.backdropIsEpisodeStill : choice.posterIsEpisodeStill
        return spoilers.hidesImage(for: state, isEpisodeStill: provenance)
    }

    private var visibleOverview: String? {
        if let state = choice.episodeWatchState, spoilers.hidesOverview(for: state) { return nil }
        return choice.overview
    }

    var body: some View {
        ZStack {
            WatchPartyBackdrop(url: choice.backdropURL ?? choice.posterURL,
                               thumbhash: choice.backdropURL != nil ? choice.backdropThumbhash : choice.posterThumbhash,
                               isPoster: choice.backdropURL == nil,
                               hidesStill: hidesStill)
            ScrollView {
                VStack(alignment: .leading, spacing: WatchPartyMetrics.body * 1.4) {
                    HStack(alignment: .bottom, spacing: WatchPartyMetrics.body) {
                        WatchPartyPoster(url: choice.posterURL, thumbhash: choice.posterThumbhash, width: posterWidth,
                                         hidesStill: choice.episodeWatchState.map { spoilers.hidesImage(for: $0, isEpisodeStill: choice.posterIsEpisodeStill) } ?? false)
                            .shadow(color: .black.opacity(0.6), radius: 16, y: 10)
                        VStack(alignment: .leading, spacing: 8) {
                            WatchPartyEyebrow(text: purpose == .suggest ? .watchPartyPickerSuggestToParty : .watchPartyPickerWatchTogether)
                            Text(choice.title)
                                .font(.system(size: WatchPartyMetrics.heroTitle * 0.9, weight: .bold))
                                .tracking(-1)
                                .foregroundStyle(Color.siloOnSurface)
                                .lineLimit(3)
                                .minimumScaleFactor(0.7)
                            let facts = (choice.shownSubtitle.map { [$0] } ?? []) + choice.facts
                            if !facts.isEmpty {
                                Text(facts.joined(separator: " · "))
                                    .font(.system(size: WatchPartyMetrics.body))
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                        }
                    }
                    if let overview = visibleOverview, !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: WatchPartyMetrics.body))
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(6)
                    }
                    Button { Task { await submit() } } label: {
                        Label(actionTitle, systemImage: purpose == .suggest ? "plus" : "checkmark")
                    }
                    .buttonStyle(WatchPartyButtonStyle(kind: .primary))
                    .disabled(session.locksControls || !session.isEngaged)
                    .accessibilityIdentifier("watchParty.confirmSelection")
                    #if os(tvOS)
                    .focused($confirmFocused)
                    #endif
                    if let series = choice.seriesLink {
                        Button { browsedSeries = series } label: {
                            Label(.watchPartyConfirmAllEpisodes, systemImage: "list.bullet")
                        }
                        .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                        .accessibilityIdentifier("watchParty.browseSeries")
                    }
                    if let onHide {
                        Button(action: onHide) { Label(.watchPartyNextHide, systemImage: "eye.slash") }
                            .buttonStyle(WatchPartyButtonStyle(kind: .secondary))
                    }
                    if session.capabilities?.memberState == true {
                        VStack(alignment: .leading, spacing: 10) {
                            WatchPartyEyebrow(text: .watchPartyWhoSeenTitle)
                            if choiceHistory.isLoading {
                                Text(.watchPartyWhoSeenChecking)
                                    .font(.system(size: WatchPartyMetrics.caption))
                                    .foregroundStyle(Color.siloSecondaryText)
                            } else if let item = choiceHistory.value(for: historyQuery)?.items.first(where: { $0.contentId == choice.contentId }) {
                                ForEach(session.room?.members ?? []) { member in
                                    let state = item.members.first { $0.userId == member.userId && $0.profileId == member.profileId }
                                    HStack {
                                        Text(member.displayName).foregroundStyle(Color.siloOnSurface)
                                        Spacer()
                                        Text(watchPartyHistoryLabel(state)).foregroundStyle(Color.siloSecondaryText)
                                    }
                                    .font(.system(size: WatchPartyMetrics.body))
                                }
                            }
                        }
                    }
                    if let message = session.errorMessage {
                        WatchPartyBanner(message: message, tone: .warning)
                    }
                }
                .padding(WatchPartyMetrics.pageInset)
                #if !os(tvOS)
                // Let the backdrop show above the poster, as in the lobby.
                .padding(.top, 150)
                #else
                .padding(.top, 8)
                #endif
            }
        }
        #if !os(tvOS)
        .siloNavigationTitleDisplayMode(.inline)
        #endif
        #if os(tvOS)
        .toolbar(.hidden, for: .navigationBar)
        .defaultFocus($confirmFocused, true, priority: .userInitiated)
        #endif
        .navigationDestination(item: $browsedSeries) { series in
            WatchPartyEpisodePicker(session: session, purpose: purpose, series: series,
                                    initialSeasonNumber: choice.seasonNumber, initialEpisodeId: choice.contentId,
                                    onComplete: onComplete)
        }
        .task(id: historyQuery) { [query = historyQuery] in
            let id = choiceHistory.begin(query)
            guard let query else { return }
            let history = await session.readMemberState(query)
            guard !Task.isCancelled else { return }
            choiceHistory.finish(history, request: id, current: historyQuery)
        }
    }

    private var actionTitle: LocalizedStringResource {
        if purpose == .suggest { return .watchPartyConfirmAddSuggestion }
        return session.room?.phase == .lobby && session.capabilities?.stagedSelection == true
            ? .watchPartyConfirmChoose : .watchPartyConfirmPlayForEveryone
    }

    private func submit() async {
        let succeeded: Bool
        if purpose == .suggest {
            succeeded = await session.addSuggestion(WatchPartyNewSuggestion(contentId: choice.contentId,
                contentType: choice.type, title: choice.title, subtitle: choice.subtitle,
                posterUrl: choice.posterURL, note: nil))
        } else {
            succeeded = await session.select(WatchPartySelection(contentId: choice.contentId), preview: choice.lobbyPreview)
        }
        if succeeded { onComplete() }
    }
}

private func watchPartyHistoryLabel(_ state: WatchPartyMemberWatchState?) -> LocalizedStringResource {
    guard let state else { return .watchPartyWhoSeenNoHistory }
    let label: LocalizedStringResource
    switch state.state {
    case "watched", "completed", "played": label = .watchPartyWhoSeenWatched
    case "in_progress", "inprogress": label = .watchPartyWhoSeenInProgress
    default: label = .watchPartyWhoSeenNotWatched
    }
    return state.onWatchlist ? .watchPartyWhoSeenWatchlist(AppLanguage.string(label)) : label
}
