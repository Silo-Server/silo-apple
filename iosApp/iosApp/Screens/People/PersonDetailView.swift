import SwiftUI
import os

enum PersonMediaFilter: String, CaseIterable, Identifiable {
    case all
    case movies
    case series

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .all: .personFilterAll
        case .movies: .personFilterMovies
        case .series: .personFilterSeries
        }
    }

    var catalogType: String? {
        switch self {
        case .all: nil
        case .movies: "movie"
        case .series: "series"
        }
    }

    var requestMediaType: RequestMediaType {
        switch self {
        case .all: .all
        case .movies: .movie
        case .series: .series
        }
    }
}

@Observable
@MainActor
final class PersonDetailViewModel {
    let personId: String
    var person: Person?
    var items: [BrowseItem] = []
    var isLoadingPerson = false
    var isLoadingItems = false
    var error: ErrorState?
    var hasMore = true
    var selectedFilter: PersonMediaFilter = .all
    var availableFilters = PersonMediaFilter.allCases
    var totalItems: Int?
    var isRefreshingMetadata = false
    /// The server lists a person's titles missing from the library.
    var missingTitlesAvailable = false
    var filmographyView: PersonFilmographyView = .library
    let missingTitles: PersonMissingTitlesModel

    private static let metadataRefreshWindowSeconds: TimeInterval = 120
    private static let metadataRefreshPollInterval: Duration = .seconds(3)
    /// Consecutive unchanged polls after which the person is treated as
    /// settled — the server refresh ran and this is all the metadata it has.
    private static let metadataRefreshSettledPollCount = 5
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "PersonDetail"
    )
    private let pageSize = 60
    /// Where the next credits page starts; `nil` before the first page and
    /// after the last one.
    private var continuation: APIv2CatalogContinuation?
    private var generation = 0
    /// The filter the library credits on hand were read with. Filtering the
    /// Not in library view leaves them unread; returning to In library reads
    /// them again only when the filter moved.
    private var libraryFilter: PersonMediaFilter = .all
    private var metadataRefreshTask: Task<Void, Never>?
    private var autoRefreshRequestedPersonId: String?
    private var metadataRefreshExhaustedPersonId: String?

    #if os(tvOS)
    private var prefetchedPosterURLs: Set<URL> = []
    #endif

    private let api: SiloAPI
    private let features: RequestsFeatureStore
    private var capabilityProbesStarted = 0
    private(set) var newestCapabilityAnswer = 0

    init(personId: String, api: SiloAPI = .shared, features: RequestsFeatureStore = .shared) {
        self.personId = personId
        self.api = api
        self.features = features
        self.missingTitles = PersonMissingTitlesModel(api: api, features: features)
        missingTitles.onAccessLost = { [weak self] in await self?.missingTitlesAccessLost() }
    }

    /// The requests status once known: the page re-checks the Not in
    /// library capability when it changes (`requestsStatusChanged()`).
    struct RequestsStatus: Equatable {
        let isEnabled: Bool
        let isSwitchedOff: Bool
    }

    var requestsStatus: RequestsStatus? {
        features.isResolved ? RequestsStatus(isEnabled: features.isEnabled, isSwitchedOff: features.isSwitchedOff) : nil
    }

    /// The app came back to the foreground. With requests switched off the
    /// status reads the same for every profile, so only the capability can
    /// tell that this profile was blocked or unblocked meanwhile. A Not in
    /// library list on screen also reads the status again, with its cards
    /// inert until both answered: the app may not have refreshed it (a Mac
    /// app switched away rarely reaches the background).
    func returnedToForeground() async {
        if activeView == .missing,
           missingTitles.shows(personId: personId, mediaType: selectedFilter.requestMediaType) {
            await revalidateMissingTitles()
        } else {
            await recheckMissingTitles()
        }
    }

    /// Requests opened, closed or turned to a refusal for this profile: the
    /// capability's `allowed` follows the profile's access, so read it again.
    /// A denied profile loses the list and the toggle, and gets them back
    /// once requests are open to it again.
    func requestsStatusChanged() async {
        await recheckMissingTitles()
        if activeView == .missing { await missingTitles.reloadIfRequestsTurnedOn() }
    }

    private func missingTitlesAccessLost() async {
        await applyMissingTitlesAvailability(false)
        await recheckMissingTitles()
    }

    private func recheckMissingTitles() async {
        guard let answer = await probeMissingTitles() else { return }
        await applyMissingTitlesAvailability(answer)
    }

    /// One Not in library capability answer, numbered by when its probe
    /// started.
    private struct CapabilityAnswer {
        let ordinal: Int
        let available: Bool
    }

    /// Reads the Not in library capability. Probes are numbered as they
    /// start, as in `RequestsFeatureStore`: an older answer that lands late
    /// cannot undo a newer one. Nil for a failed or outdated probe.
    private func probeMissingTitles() async -> CapabilityAnswer? {
        capabilityProbesStarted &+= 1
        let ordinal = capabilityProbesStarted
        guard let available = await api.personMissingTitlesAvailable(), ordinal > newestCapabilityAnswer else {
            return nil
        }
        newestCapabilityAnswer = ordinal
        return CapabilityAnswer(ordinal: ordinal, available: available)
    }

    /// Applies a capability answer unless a newer probe answered since,
    /// for example while a reload waited on the credits.
    private func applyMissingTitlesAvailability(_ answer: CapabilityAnswer) async {
        guard answer.ordinal == newestCapabilityAnswer else { return }
        await applyMissingTitlesAvailability(answer.available)
    }

    /// Shows or hides the Not in library toggle. Losing it drops the list
    /// and selects In library, so the toggle comes back on In library and
    /// choosing Not in library then reads the list afresh.
    private func applyMissingTitlesAvailability(_ available: Bool) async {
        missingTitlesAvailable = available
        if !available {
            missingTitles.drop()
            filmographyView = .library
        }
        await settleLibraryFilterIfShown()
    }

    /// Cancel the manually-spawned refresh poll when this page leaves the
    /// nav stack. SwiftUI only auto-cancels `.task`; this task otherwise
    /// retains the view model and keeps mutating state after the route pops.
    func stopMetadataRefresh() {
        guard metadataRefreshTask != nil || isRefreshingMetadata else { return }
        Self.logger.debug("stopMetadataRefresh personId=\(self.personId, privacy: .public)")
        metadataRefreshTask?.cancel()
        metadataRefreshTask = nil
        isRefreshingMetadata = false
    }

    func resumeMetadataRefreshIfNeeded() {
        scheduleMetadataRefreshIfNeeded(for: person)
    }

    var isInitialLoading: Bool {
        person == nil && (isLoadingPerson || isLoadingItems)
    }

    var showsViewToggle: Bool {
        PersonFilmographyView.showsToggle(capabilityAvailable: missingTitlesAvailable, tmdbId: person?.tmdbId)
    }

    /// The view on screen: the library's titles unless the toggle shows.
    var activeView: PersonFilmographyView {
        showsViewToggle ? filmographyView : .library
    }

    /// The type filters on offer. The missing titles are not limited to the
    /// types the library has.
    var visibleFilters: [PersonMediaFilter] {
        activeView == .missing ? PersonMediaFilter.allCases : availableFilters
    }

    func selectView(_ view: PersonFilmographyView) async {
        guard view != filmographyView else { return }
        filmographyView = view
        missingTitles.clearRequestError()
        if view == .missing, missingTitles.shows(personId: personId, mediaType: selectedFilter.requestMediaType) {
            await revalidateMissingTitles()
            return
        }
        await settleLibraryFilterIfShown()
        await loadMissingTitlesIfShown()
    }

    /// Back on a list already read: reads the capability (for a block or
    /// unblock the requests status cannot show while it is off) and the
    /// requests status together, with the cards inert until both answered.
    /// Only the revalidation still current for Not in library frees them.
    private func revalidateMissingTitles() async {
        let token = missingTitles.beginRevalidation()
        async let capability = probeMissingTitles()
        async let status: Void = features.refresh()
        let answer = await capability
        await status
        if let answer { await applyMissingTitlesAvailability(answer) }
        guard missingTitles.endRevalidation(token), activeView == .missing else { return }
        if missingTitles.refreshFailed {
            await loadMissingTitlesIfShown()
        } else {
            await missingTitles.reloadIfRequestsTurnedOn()
        }
    }

    /// In library offers only the types the library has: a filter picked
    /// under Not in library falls back to All, and the credits are read
    /// again when their filter moved.
    private func settleLibraryFilterIfShown() async {
        guard activeView == .library else { return }
        if !availableFilters.contains(selectedFilter) { selectedFilter = .all }
        if selectedFilter != libraryFilter { await reloadLibraryCredits() }
    }

    func reloadMissingTitles() async {
        await missingTitles.load(personId: personId, mediaType: selectedFilter.requestMediaType, force: true)
    }

    func requestMissingTitle(_ title: PersonMissingTitle) async {
        await missingTitles.request(title)
    }

    private func loadMissingTitlesIfShown(force: Bool = false) async {
        guard activeView == .missing else { return }
        await missingTitles.load(personId: personId, mediaType: selectedFilter.requestMediaType, force: force)
    }

    func loadInitial() async {
        guard person == nil, items.isEmpty, !isLoadingPerson, !isLoadingItems else { return }
        await reload()
    }

    func reload() async {
        generation += 1
        let currentGeneration = generation
        libraryFilter = selectedFilter
        resetFilmography()
        error = nil

        isLoadingPerson = person == nil
        defer { isLoadingPerson = false }

        // Credits need only `personId`, so they load alongside the person read.
        async let firstPage: Void = fetchPage(reset: true, generation: currentGeneration)
        async let availability: Void = refreshAvailableFilters(generation: currentGeneration)
        async let missingCapability = probeMissingTitles()
        do {
            if person == nil {
                person = try await api.person(id: personId)
            }
            scheduleMetadataRefreshIfNeeded(for: person)
        } catch {
            if currentGeneration == generation {
                self.error = ErrorState(error)
            }
        }
        await firstPage
        await availability
        // A failed or outdated probe keeps the toggle as it was rather than
        // moving the viewer off Not in library.
        if let answer = await missingCapability {
            await applyMissingTitlesAvailability(answer)
        } else {
            await settleLibraryFilterIfShown()
        }
        await loadMissingTitlesIfShown(force: true)
    }

    /// Filters the list in view only: the hidden library credits are read
    /// when In library shows again.
    func applyFilter(_ filter: PersonMediaFilter) async {
        guard filter != selectedFilter else { return }
        selectedFilter = filter
        if activeView == .missing {
            await loadMissingTitlesIfShown()
        } else {
            await reloadLibraryCredits()
        }
    }

    private func reloadLibraryCredits() async {
        generation += 1
        let currentGeneration = generation
        libraryFilter = selectedFilter
        resetFilmography()
        error = nil
        await fetchPage(reset: true, generation: currentGeneration)
    }

    func loadMoreIfNeeded() async {
        guard hasMore, !isLoadingItems else { return }
        await fetchPage(reset: false, generation: generation)
    }

    #if os(tvOS)
    func prefetchPosters(in range: Range<Int>) {
        let urls = items[safe: range]
            .compactMap(\.posterUrl)
            .compactMap(URL.init(string:))
        let newURLs = urls.filter { prefetchedPosterURLs.insert($0).inserted }
        guard !newURLs.isEmpty else { return }
        PosterImageCache.prefetchArtworkData(newURLs)
    }
    #endif

    private func scheduleMetadataRefreshIfNeeded(for person: Person?) {
        guard let person else { return }
        guard person.isMetadataIncomplete else {
            metadataRefreshTask?.cancel()
            metadataRefreshTask = nil
            isRefreshingMetadata = false
            return
        }
        guard metadataRefreshTask == nil else { return }
        guard metadataRefreshExhaustedPersonId != person.id else { return }

        let shouldQueueRefresh = autoRefreshRequestedPersonId != person.id
        if shouldQueueRefresh {
            autoRefreshRequestedPersonId = person.id
        }
        isRefreshingMetadata = true
        Self.logger.debug("startMetadataRefresh personId=\(person.id, privacy: .public) queue=\(shouldQueueRefresh, privacy: .public)")
        metadataRefreshTask = Task { [weak self] in
            await self?.runMetadataAutoRefresh(
                for: person.id,
                shouldQueueRefresh: shouldQueueRefresh
            )
        }
    }

    /// Whether the read-only poll still runs after the server rejected the
    /// refresh dispatch. A rate limit or a transient server error leaves the
    /// refresh a plain person read queues when one is due, and a malformed
    /// receipt may still mean the refresh was queued. A missing person, an
    /// unconfigured refresh queue (503), a refused credential, request or
    /// client, or a v1-only server means the read cannot queue one either.
    nonisolated static func pollsAfterRejectedRefresh(_ error: APIv2Error) -> Bool {
        let status: Int
        switch error {
        case .problem(let problem): status = problem.status
        case .httpStatus(let code): status = code
        case .incompleteCatalogRead: return true
        default: return false
        }
        return (200..<300).contains(status) || status == 429 || ((500...599).contains(status) && status != 503)
    }

    private func runMetadataAutoRefresh(for personId: String, shouldQueueRefresh: Bool) async {
        defer {
            let wasCancelled = Task.isCancelled
            metadataRefreshTask = nil
            isRefreshingMetadata = false
            if !wasCancelled, person?.isMetadataIncomplete == true {
                metadataRefreshExhaustedPersonId = personId
            }
            Self.logger.debug("finishMetadataRefresh personId=\(personId, privacy: .public) cancelled=\(wasCancelled, privacy: .public)")
        }

        // The refresh is dispatched at most once per person. Viewing the
        // person already queues a provider refresh when one is due, so a
        // rejected dispatch ends the poll only when that read cannot queue one
        // either; otherwise the poll keeps watching without dispatching again.
        // A lost answer may still have queued the refresh, so it is observed
        // the same way.
        if shouldQueueRefresh {
            do {
                try await api.refreshPerson(id: personId)
            } catch is CancellationError {
                return
            } catch let error as APIv2Error {
                let keepsPolling = Self.pollsAfterRejectedRefresh(error)
                Self.logger.error("refreshPerson rejected personId=\(personId, privacy: .public) keepsPolling=\(keepsPolling, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                guard keepsPolling else { return }
            } catch HTTPError.requestIdentityChanged {
                Self.logger.debug("refreshPerson not sent personId=\(personId, privacy: .public): owner changed")
                return
            } catch {
                Self.logger.info("refreshPerson outcome unknown personId=\(personId, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }

        let deadline = Date.now.addingTimeInterval(Self.metadataRefreshWindowSeconds)
        var unchangedPolls = 0
        while !Task.isCancelled && Date.now < deadline {
            do {
                try await Task.sleep(for: Self.metadataRefreshPollInterval)
            } catch {
                return
            }

            guard !Task.isCancelled else { return }

            do {
                let updatedPerson = try await api.person(id: personId)
                guard personId == self.personId else { return }
                if updatedPerson == person {
                    unchangedPolls += 1
                    if unchangedPolls >= Self.metadataRefreshSettledPollCount {
                        Self.logger.debug("settledMetadataRefresh personId=\(personId, privacy: .public)")
                        return
                    }
                    continue
                }
                unchangedPolls = 0
                person = updatedPerson
                if !updatedPerson.isMetadataIncomplete {
                    Self.logger.debug("completeMetadataRefresh personId=\(personId, privacy: .public)")
                    isRefreshingMetadata = false
                    return
                }
            } catch {
                continue
            }
        }
    }

    /// A reset read supersedes one still on its way: the older answer fails
    /// the generation check and leaves `isLoadingItems` to the newer read.
    private func fetchPage(reset: Bool, generation currentGeneration: Int) async {
        guard reset || (hasMore && !isLoadingItems) else { return }
        isLoadingItems = true
        defer {
            if currentGeneration == generation { isLoadingItems = false }
        }

        do {
            let nextPage = reset ? nil : continuation
            let startsOver = nextPage == nil
            let page: CatalogListPage
            if let nextPage {
                page = try await api.nextCatalogPage(nextPage)
            } else {
                page = try await api.catalogPage(.personCredits(
                    personId: personId, type: selectedFilter.catalogType, limit: pageSize
                ))
            }
            guard currentGeneration == generation else { return }

            if startsOver || page.startsOver {
                items = page.response.items
            } else {
                items.append(contentsOf: page.response.items)
            }
            totalItems = page.response.total
            continuation = page.continuation
            hasMore = page.continuation != nil
        } catch {
            guard currentGeneration == generation else { return }
            self.error = ErrorState(error)
        }
    }

    private func refreshAvailableFilters(generation currentGeneration: Int) async {
        async let movies = catalogHasItems(type: "movie")
        async let series = catalogHasItems(type: "series")
        let results = await (movies, series)
        guard currentGeneration == generation else { return }

        var filters: [PersonMediaFilter] = [.all]
        if results.0 != false { filters.append(.movies) }
        if results.1 != false { filters.append(.series) }
        availableFilters = filters
    }

    /// `nil` means the availability check failed. In that case the filter
    /// remains visible rather than hiding content based on a network error.
    private func catalogHasItems(type: String) async -> Bool? {
        do {
            let response = try await api.catalogPage(
                .personCredits(personId: personId, type: type, limit: 1)
            ).response
            return !response.items.isEmpty || (response.total ?? 0) > 0
        } catch {
            return nil
        }
    }

    private func resetFilmography() {
        #if os(tvOS)
        prefetchedPosterURLs.removeAll()
        #endif
        items = []
        totalItems = nil
        continuation = nil
        hasMore = true
    }
}

struct PersonDetailView: View {
    @State private var viewModel: PersonDetailViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    init(personId: String) {
        _viewModel = State(initialValue: PersonDetailViewModel(personId: personId))
    }

    var body: some View {
        rootContent
            .onAppear {
                viewModel.resumeMetadataRefreshIfNeeded()
            }
            .task {
                await viewModel.loadInitial()
            }
            .onDisappear {
                viewModel.stopMetadataRefresh()
            }
            #if os(macOS)
            // A Mac app switched away from rarely reaches `.background`.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await viewModel.returnedToForeground() }
            }
            #else
            .onChange(of: scenePhase) { old, phase in
                guard old == .background, phase != .background else { return }
                Task { await viewModel.returnedToForeground() }
            }
            #endif
            .onChange(of: viewModel.requestsStatus) { old, _ in
                // The first answer comes with the page's own capability read.
                guard old != nil else { return }
                Task { await viewModel.requestsStatusChanged() }
            }
    }

    @ViewBuilder
    private var rootContent: some View {
        if let person = viewModel.person {
            personContent(person: person)
        } else if let error = viewModel.error {
            ErrorView(state: error, onRetry: { Task { await viewModel.reload() } })
        } else if viewModel.isInitialLoading {
            Color.clear
        } else {
            EmptyStateView(icon: "person", title: AppLanguage.string(.personNotFound, locale: locale))
                .siloPageBackground()
        }
    }

    @ViewBuilder
    private func personContent(person: Person) -> some View {
        #if os(tvOS)
        TVPersonDetailContent(person: person, viewModel: viewModel)
        #else
        refreshablePersonContent(person: person)
        #endif
    }

    #if !os(tvOS)
    private func refreshablePersonContent(person: Person) -> some View {
        PhonePersonDetailContent(person: person, viewModel: viewModel)
            .refreshable {
                async let overlayRefresh: Void = OverlayPrefsStore.shared.refresh()
                await viewModel.reload()
                await overlayRefresh
            }
    }
    #endif
}

#if os(tvOS)
private struct TVPersonDetailContent: View {
    let person: Person
    var viewModel: PersonDetailViewModel

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 48) {
                header
                    .padding(.horizontal, SiloTheme.safePadding)
                    .padding(.top, 48)

                VStack(alignment: .leading, spacing: 28) {
                    filmographyHeader

                    if viewModel.activeView == .missing {
                        PersonMissingTitlesSection(
                            model: viewModel.missingTitles,
                            onRetry: { Task { await viewModel.reloadMissingTitles() } },
                            onRequest: { await viewModel.requestMissingTitle($0) }
                        )
                    } else if viewModel.items.isEmpty && viewModel.isLoadingItems {
                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 420)
                    } else if let error = viewModel.error, viewModel.items.isEmpty {
                        ErrorView(state: error, onRetry: { Task { await viewModel.reload() } })
                            .frame(maxWidth: .infinity, minHeight: 420)
                    } else if viewModel.items.isEmpty {
                        EmptyStateView(
                            icon: "film.stack",
                            title: AppLanguage.string(.personEmpty, locale: locale),
                            subtitle: AppLanguage.string(.personEmptyBody, locale: locale)
                        )
                        .frame(maxWidth: .infinity, minHeight: 420)
                    } else {
                        TVCatalogGrid(
                            items: viewModel.items,
                            isLoading: viewModel.isLoadingItems,
                            hasMore: viewModel.hasMore,
                            onItemTap: { item in
                                router.navigate(to: .itemDetail(browseItem: item))
                            },
                            onNearEnd: { index in
                                Task { await viewModel.loadMoreIfNeeded() }
                                let end = min(index + 48, viewModel.items.count)
                                viewModel.prefetchPosters(in: index..<end)
                            }
                        )
                    }
                }
                .padding(.horizontal, SiloTheme.safePadding)
            }
            .padding(.bottom, 72)
        }
        .siloPageBackground()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 48) {
            PersonPortrait(person: person, width: 300)

            VStack(alignment: .leading, spacing: 22) {
                Text(person.name)
                    .font(.system(size: 72, weight: .bold))
                    .foregroundColor(.siloOnSurface)
                    .lineLimit(2)

                metadataRow

                if let bio = clean(person.bio) {
                    Text(bio)
                        .font(.siloBody)
                        .foregroundColor(.siloSecondaryText)
                        .lineLimit(7)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 920, alignment: .leading)
                }
            }
            .padding(.top, 10)
        }
    }

    private var metadataRow: some View {
        HStack(spacing: 12) {
            ForEach(Array(person.personMetadataBadges(locale: locale).enumerated()), id: \.offset) { _, badge in
                Text(badge)
                    .font(.siloSmall)
                    .foregroundColor(.siloOnSurface)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        Capsule()
                            .fill(Color.siloSurfaceVariant)
                    )
            }

            if viewModel.isRefreshingMetadata {
                PersonMetadataRefreshIndicator()
            }
        }
    }

    private var filmographyHeader: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                Text(.personFilmography)
                    .font(.siloHeadline)
                    .foregroundColor(.siloOnSurface)

                if let label = totalLabel {
                    Text(label)
                        .font(.siloCaption)
                        .foregroundColor(.siloSecondaryText)
                }

                Spacer()
            }

            PersonFilterBar(
                views: viewModel.showsViewToggle ? PersonFilmographyView.allCases : [],
                selectedView: viewModel.activeView,
                onSelectView: { view in Task { await viewModel.selectView(view) } },
                filters: viewModel.visibleFilters,
                selected: viewModel.selectedFilter
            ) { filter in
                Task { await viewModel.applyFilter(filter) }
            }
        }
    }

    private var totalLabel: LocalizedStringResource? {
        personFilmographyCountLabel(viewModel)
    }
}
#else
private struct PhonePersonDetailContent: View {
    let person: Person
    var viewModel: PersonDetailViewModel

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                    .padding(.horizontal, SiloTheme.padding)
                    .padding(.top, 12)

                VStack(alignment: .leading, spacing: 16) {
                    filmographyHeader

                    if viewModel.activeView == .missing {
                        PersonMissingTitlesSection(
                            model: viewModel.missingTitles,
                            onRetry: { Task { await viewModel.reloadMissingTitles() } },
                            onRequest: { await viewModel.requestMissingTitle($0) }
                        )
                        .padding(.horizontal, SiloTheme.padding)
                    } else if viewModel.items.isEmpty && viewModel.isLoadingItems {
                        ProgressView()
                            .tint(.siloOnSurface)
                            .frame(maxWidth: .infinity, minHeight: 180)
                    } else if let error = viewModel.error, viewModel.items.isEmpty {
                        ErrorView(state: error, onRetry: { Task { await viewModel.reload() } })
                            .frame(maxWidth: .infinity, minHeight: 260)
                    } else if viewModel.items.isEmpty {
                        EmptyStateView(
                            icon: "film",
                            title: AppLanguage.string(.personEmpty, locale: locale),
                            subtitle: AppLanguage.string(.personEmptyBody, locale: locale)
                        )
                        .frame(maxWidth: .infinity, minHeight: 260)
                    } else {
                        CatalogGrid(
                            items: viewModel.items,
                            isLoading: viewModel.isLoadingItems,
                            hasMore: viewModel.hasMore,
                            onItemTap: { item in
                                router.navigate(to: .itemDetail(browseItem: item))
                            },
                            onLoadMore: {
                                Task { await viewModel.loadMoreIfNeeded() }
                            }
                        )
                        .padding(.horizontal, SiloTheme.padding)
                    }
                }
            }
            .padding(.bottom, SiloTheme.largePadding)
        }
        .siloPageBackground()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            PersonPortrait(person: person, width: 132)

            VStack(alignment: .leading, spacing: 10) {
                Text(person.name)
                    .font(.system(size: 30, weight: .bold))
                    .foregroundColor(.siloOnSurface)
                    .lineLimit(3)

                metadataWrap

                if let bio = clean(person.bio) {
                    PersonBiography(text: bio)
                }
            }
        }
    }

    private var metadataWrap: some View {
        FlowLayout(spacing: 6) {
            ForEach(Array(person.personMetadataBadges(locale: locale).enumerated()), id: \.offset) { _, badge in
                Text(badge)
                    .font(.siloSmall)
                    .foregroundColor(.siloOnSurface)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(Color.siloSurfaceVariant)
                    )
            }

            if viewModel.isRefreshingMetadata {
                PersonMetadataRefreshIndicator()
            }
        }
    }

    private var filmographyHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(.personFilmography)
                    .font(.siloHeadline)
                    .foregroundColor(.siloOnSurface)

                if let label = personFilmographyCountLabel(viewModel) {
                    Text(label)
                        .font(.siloCaption)
                        .foregroundColor(.siloSecondaryText)
                }

                Spacer()
            }
            .padding(.horizontal, SiloTheme.padding)

            if viewModel.showsViewToggle {
                Picker(selection: Binding(
                    get: { viewModel.activeView },
                    set: { view in Task { await viewModel.selectView(view) } }
                )) {
                    ForEach(PersonFilmographyView.allCases) { view in
                        Text(view.title).tag(view)
                    }
                } label: {
                    Text(.personFilmography)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360)
                .padding(.horizontal, SiloTheme.padding)
            }

            PersonFilterBar(filters: viewModel.visibleFilters, selected: viewModel.selectedFilter) { filter in
                Task { await viewModel.applyFilter(filter) }
            }
            .padding(.horizontal, SiloTheme.padding)
        }
    }
}
#endif

#if !os(tvOS)
/// The biography, clipped to eight lines. When that cuts text off, a More
/// control (or a tap on the text) shows all of it; a short biography shows
/// no control.
private struct PersonBiography: View {
    let text: String

    @State private var isExpanded = false
    @State private var clippedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var isClipped: Bool { fullHeight > clippedHeight + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(.siloBody)
                .foregroundColor(.siloSecondaryText)
                .lineLimit(isExpanded ? nil : 8)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                    if !isExpanded { clippedHeight = height }
                }
                // The same text at the same width with no line limit, to
                // learn whether eight lines cut anything off.
                .background(alignment: .top) {
                    Text(text)
                        .font(.siloBody)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { fullHeight = $0 }
                }
                .contentShape(Rectangle())
                .onTapGesture { if isClipped { toggle() } }

            if isClipped {
                Button(action: toggle) { Text(isExpanded ? .personBioLess : .personBioMore) }
                    .buttonStyle(.plain)
                    .font(.siloBody.weight(.semibold))
                    .foregroundColor(.siloOnSurface)
            }
        }
    }

    private func toggle() {
        withAnimation(.easeInOut(duration: SiloTheme.normalDuration)) { isExpanded.toggle() }
    }
}
#endif

private struct PersonPortrait: View {
    let person: Person
    let width: CGFloat

    private var height: CGFloat { width * 1.5 }

    var body: some View {
        ZStack {
            Color.siloSurfaceElevated

            if let photoUrl = clean(person.photoUrl) {
                AsyncImageView(
                    url: photoUrl,
                    thumbhash: person.photoThumbhash,
                    targetSize: CGSize(width: width, height: height),
                    contentMode: .fill
                )
            } else {
                Text(person.initials)
                    .font(.system(size: width * 0.28, weight: .semibold))
                    .foregroundColor(.siloSecondaryText)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: SiloTheme.cornerRadius)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
    }
}

private struct PersonMetadataRefreshIndicator: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(controlSize)
                .tint(.siloOnSurface)

            Text(.personLoadingMetadata)
                .font(.siloSmall)
                .foregroundColor(.siloSecondaryText)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(
            Capsule()
                .fill(Color.siloSurfaceVariant.opacity(0.72))
        )
        .accessibilityElement(children: .combine)
    }

    private var controlSize: ControlSize {
        #if os(tvOS)
        .regular
        #else
        .small
        #endif
    }

    private var horizontalPadding: CGFloat {
        #if os(tvOS)
        16
        #else
        9
        #endif
    }

    private var verticalPadding: CGFloat {
        #if os(tvOS)
        8
        #else
        5
        #endif
    }
}

private struct PersonFilterBar: View {
    /// The In library / Not in library toggle, drawn ahead of the type
    /// filters on Apple TV, where one row keeps the focus path short.
    var views: [PersonFilmographyView] = []
    var selectedView: PersonFilmographyView = .library
    var onSelectView: (PersonFilmographyView) -> Void = { _ in }
    let filters: [PersonMediaFilter]
    let selected: PersonMediaFilter
    let onSelect: (PersonMediaFilter) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(views) { view in
                    PersonFilterButton(
                        title: view.title,
                        isSelected: view == selectedView,
                        action: { onSelectView(view) }
                    )
                }
                if !views.isEmpty {
                    Capsule()
                        .fill(Color.white.opacity(0.16))
                        .frame(width: 2, height: 28)
                        .padding(.horizontal, 12)
                        .accessibilityHidden(true)
                }
                ForEach(filters) { filter in
                    PersonFilterButton(
                        title: filter.title,
                        isSelected: filter == selected,
                        action: { onSelect(filter) }
                    )
                }
            }
            #if os(tvOS)
            .padding(.vertical, 8)
            #endif
            .mouseDragScrolling()
        }
        .scrollClipDisabled()
    }
}

private struct PersonFilterButton: View {
    let title: LocalizedStringResource
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.siloCaption)
                .foregroundColor(foregroundColor)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, verticalPadding)
                .background(
                    Capsule()
                        .fill(backgroundColor)
                )
                .overlay(
                    Capsule()
                        .stroke(strokeColor, lineWidth: isFocused ? 2 : 1)
                )
        }
        .buttonStyle(.siloFlat)
        .focused($isFocused)
        .scaleEffect(isFocused ? 1.06 : 1.0)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
    }

    private var foregroundColor: Color {
        isSelected || isFocused ? .siloOnSurface : .siloSecondaryText
    }

    private var backgroundColor: Color {
        if isSelected { return .siloSurfaceVariant }
        if isFocused { return Color.siloSurfaceVariant.opacity(0.8) }
        return Color.siloSurfaceElevated.opacity(0.55)
    }

    private var strokeColor: Color {
        isFocused ? .siloOnSurface.opacity(0.85) : Color.white.opacity(isSelected ? 0.16 : 0.08)
    }

    private var horizontalPadding: CGFloat {
        #if os(tvOS)
        22
        #else
        12
        #endif
    }

    private var verticalPadding: CGFloat {
        #if os(tvOS)
        10
        #else
        7
        #endif
    }
}

private extension Person {
    var isMetadataIncomplete: Bool {
        clean(bio) == nil || clean(photoUrl) == nil || clean(birthDate) == nil
    }

    var initials: String {
        let parts = name
            .split(separator: " ")
            .prefix(2)
            .compactMap(\.first)
        let value = String(parts).uppercased()
        return value.isEmpty ? "?" : value
    }

    /// Birth, death or age, and birthplace, in the language `locale` shows.
    func personMetadataBadges(locale: Locale) -> [String] {
        var badges: [String] = []
        if let birthDate = formattedPersonDate(birthDate) {
            badges.append(AppLanguage.string(.personBorn(birthDate), locale: locale))
        }
        if let deathDate = formattedPersonDate(deathDate) {
            badges.append(AppLanguage.string(.personDied(deathDate), locale: locale))
        } else if let age = personAge(from: birthDate) {
            badges.append(AppLanguage.string(.personYearsOld(age), locale: locale))
        }
        if let birthplace = clean(birthplace) {
            badges.append(birthplace)
        }
        return badges
    }
}

@MainActor
private func personFilmographyCountLabel(_ viewModel: PersonDetailViewModel) -> LocalizedStringResource? {
    if viewModel.activeView == .missing {
        return personFilmographyCountLabel(
            total: nil,
            loaded: viewModel.missingTitles.list?.items.count ?? 0,
            hasMore: viewModel.missingTitles.hasMore
        )
    }
    return personFilmographyCountLabel(
        total: viewModel.totalItems,
        loaded: viewModel.items.count,
        hasMore: viewModel.hasMore
    )
}

private func personFilmographyCountLabel(total: Int?, loaded: Int, hasMore: Bool) -> LocalizedStringResource? {
    if let total {
        return .libraryTitleCount(count: total, LocaleFormat.groupedCount(total))
    }
    guard loaded > 0 else { return nil }
    return hasMore
        ? .libraryTitleCountMore(count: loaded, LocaleFormat.groupedCount(loaded))
        : .libraryTitleCount(count: loaded, LocaleFormat.groupedCount(loaded))
}

private func clean(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

private func formattedPersonDate(_ value: String?) -> String? {
    guard let date = parsePersonDate(value) else { return clean(value) }
    return LocaleFormat.dateFormatter(dateStyle: .medium, calendar: Calendar(identifier: .gregorian)).string(from: date)
}

private func personAge(from birthValue: String?) -> Int? {
    guard let birthDate = parsePersonDate(birthValue) else { return nil }
    let years = Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year
    guard let years, years >= 0 else { return nil }
    return years
}

private func parsePersonDate(_ value: String?) -> Date? {
    guard let value = clean(value) else { return nil }
    return SelfDateFormatter.personISO.date(from: value)
}

private enum SelfDateFormatter {
    static let personISO: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

#if os(tvOS)
private extension Array {
    subscript(safe range: Range<Int>) -> ArraySlice<Element> {
        let lower = Swift.max(0, range.lowerBound)
        let upper = Swift.min(count, range.upperBound)
        guard lower < upper else { return [] }
        return self[lower..<upper]
    }
}
#endif
