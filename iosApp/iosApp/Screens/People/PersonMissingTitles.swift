import SwiftUI

/// Requests sent from a person page's cards, kept by the page for every
/// list it opens.
@Observable
@MainActor
final class PersonTitleRequests {
    fileprivate(set) var sending: Set<String> = []
    var error: String?
}

/// The movies and series a person is credited on that the library doesn't
/// have, read page by page like a Discover row. Another filter, or opening
/// the view again, starts a new model.
@Observable
@MainActor
final class PersonMissingTitlesModel {
    let filter: PersonMediaFilter
    let requests: PersonTitleRequests
    private(set) var results: [RequestMediaResult] = []
    private(set) var hasMore = true
    private(set) var isLoading = false
    /// A first page that failed; a later page's failure keeps what loaded.
    private(set) var error: ErrorState?
    private(set) var moreFailed = false
    /// The server refused the list or a request: requests are off, for
    /// everyone or for this viewer.
    private(set) var isRefused = false

    private let personId: String
    private let api: SiloAPI
    private var cursor: String?
    private var checkedOwnRequests = false
    private var seen: Set<String> = []
    /// Requests heard of while a page is on its way: its answer may be older.
    private var heardWhileLoading: [MediaRequest] = []
    /// Who the first page was read for. Later pages and requests are sent
    /// for this owner or not at all.
    private var owner: CapturedOrdinaryRequestAuth?

    init(personId: String, filter: PersonMediaFilter, api: SiloAPI, requests: PersonTitleRequests) {
        self.personId = personId
        self.filter = filter
        self.api = api
        self.requests = requests
    }

    func loadMore() async {
        guard hasMore, !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            if owner == nil { owner = await api.captureOrdinaryRequestAuth() }
            guard let owner else { throw HTTPError.requestIdentityChanged }
            // A page can hold only titles already shown, or none that the
            // profile may see. The grid then has no new last card to scroll
            // to, so read on until a page adds something.
            let shown = results.count
            while hasMore, results.count == shown {
                let startedAt = ContinuousClock.now
                heardWhileLoading = []
                let page = try await api.personMissingTitles(
                    personId: personId, mediaType: filter.requestMediaType, cursor: cursor, owner: owner
                )
                // The catalog omits completed downloads awaiting import.
                // Check /mine once for the list, including later pages.
                let cache = RequestDetailCache.shared
                if !checkedOwnRequests, page.items.contains(where: \.request.requestable) {
                    let mineStartedAt = ContinuousClock.now
                    let mine = try? await api.myRequests()
                    guard api.ownerSnapshot.matches(owner) else { throw HTTPError.requestIdentityChanged }
                    if let mine {
                        cache.storeOwnRecords(mine, startedAt: mineStartedAt)
                        checkedOwnRequests = true
                    }
                }
                var additions = page.items.filter { seen.insert($0.id).inserted }
                for index in additions.indices where additions[index].request.requestable {
                    if let record = cache.blockingOwnRecord(Self.key(additions[index])) {
                        additions[index].request = RequestState(from: record)
                    }
                }
                results += additions
                heardWhileLoading.forEach { results.applyRequestUpdate($0) }
                if checkedOwnRequests {
                    RequestsEventBus.shared.settleCreates(
                        Set(additions.filter(\.request.requestable).map(Self.key)), readStartedAt: startedAt
                    )
                }
                moreFailed = false
                hasMore = page.nextCursor != nil && page.nextCursor != cursor
                cursor = page.nextCursor
            }
        } catch where cursor != nil && APIv2Error.isCatalogRestart(error) {
            // What the viewer may see changed, so nothing shown counts.
            results = []
            seen = []
            cursor = nil
            checkedOwnRequests = false
            isLoading = false
            await loadMore()
        } catch {
            if RequestsFeatureStore.shouldReprobe(after: error) {
                isRefused = true
            } else if results.isEmpty {
                self.error = ErrorState(error)
            } else {
                moreFailed = true
            }
        }
    }

    func offersRequest(_ title: RequestMediaResult) -> Bool {
        let key = Self.key(title)
        let cache = RequestDetailCache.shared
        return title.request.requestable && checkedOwnRequests && !cache.needsOwnRecordRefresh(key)
            && cache.blockingOwnRecord(key) == nil
            && (requests.sending.contains(title.id) || !RequestsEventBus.shared.isCreateHeld(key))
    }

    private static func key(_ title: RequestMediaResult) -> RequestDetailCache.Key {
        .init(mediaType: title.mediaType, tmdbId: title.tmdbId)
    }

    /// One tap, no confirmation, as on the request page.
    func request(_ title: RequestMediaResult) async {
        // A menu can outlive the card state that opened it.
        guard let title = results.first(where: { $0.id == title.id }),
              offersRequest(title), let owner, requests.sending.insert(title.id).inserted else { return }
        defer { requests.sending.remove(title.id) }
        let bus = RequestsEventBus.shared
        let hold = bus.holdCreate(Self.key(title))
        do {
            let record = try await api.createRequest(CreateRequestInput(result: title), owner: owner)
            // Another profile's screens must not hear of this request.
            if await api.isCurrentOwner(owner) {
                applyRequestUpdate(record)
                bus.publish(record)
            }
            bus.releaseCreate(hold)
        } catch where RequestMutationFailure.isUncertain(error) {
            let isCurrent = await api.isCurrentOwner(owner)
            bus.createWentUnanswered(hold)
            requests.error = RequestErrorCopy.unconfirmedSubmitMessage
            // Its request page must not offer Request from this card either.
            if isCurrent { bus.requestTitleRefresh(Self.key(title)) }
        } catch {
            bus.releaseCreate(hold)
            if RequestsFeatureStore.shouldReprobe(after: error) {
                isRefused = true
            } else {
                requests.error = RequestErrorCopy.message(for: error)
            }
        }
    }

    func applyRequestUpdate(_ record: MediaRequest) {
        results.applyRequestUpdate(record)
        if isLoading { heardWhileLoading.append(record) }
    }

    func applyTitleState(_ update: RequestTitleStateUpdate) {
        results.applyTitleState(update)
    }
}

/// The Not in library view of a person's filmography.
struct PersonMissingTitlesSection: View {
    let model: PersonMissingTitlesModel
    /// Reads the first page, the next one, or a failed one again.
    let onLoadMore: () -> Void
    let onRequest: (RequestMediaResult) -> Void

    @Environment(\.locale) private var locale
    #if os(tvOS)
    @Environment(AppRouter.self) private var router
    @State private var uiCustomization = UICustomizationPreferences.shared
    #endif

    var body: some View {
        content
            .onReceive(RequestsEventBus.shared.recordChanges) { change in
                if !change.removed { model.applyRequestUpdate(change.record) }
            }
            .onReceive(RequestsEventBus.shared.titleChanges) { model.applyTitleState($0) }
    }

    @ViewBuilder
    private var content: some View {
        if let error = model.error {
            ErrorView(state: error, onRetry: onLoadMore)
                .frame(maxWidth: .infinity, minHeight: minimumHeight)
        } else if !model.results.isEmpty {
            VStack(spacing: 28) {
                grid
                if model.moreFailed {
                    // Stays while it tries again: Apple TV's focus is on it.
                    Button(.requestsDiscoverRowLoadMoreFailed, action: onLoadMore)
                        .disabledWhileBusy(model.isLoading)
                        .frame(maxWidth: .infinity)
                        #if os(tvOS)
                        // Within reach of every card in a short last row.
                        .focusSection()
                        #endif
                } else if model.isLoading {
                    ProgressView()
                        .tint(.siloOnSurface)
                        .frame(maxWidth: .infinity)
                }
            }
        } else if model.hasMore {
            #if os(tvOS)
            Color.clear.frame(maxWidth: .infinity, minHeight: minimumHeight)
            #else
            RequestPosterGrid(results: [], placeholderCount: 9)
            #endif
        } else {
            EmptyStateView(icon: "checkmark.circle", title: AppLanguage.string(.personMissingEmpty, locale: locale))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: minimumHeight)
        }
    }

    #if os(tvOS)
    private var minimumHeight: CGFloat { 420 }

    /// `TVCatalogGrid`'s columns and spacing, so both views line up.
    private var grid: some View {
        let posterSize = uiCustomization.cardPresentation.posterSize
        let columnCount = AdaptiveColumns.tvPosterCount(standardCount: 6, posterSize: posterSize)
        return TVCatalogGridRows(
            items: model.results, columnCount: columnCount, columnSpacing: 40, rowSpacing: 60
        ) { index, title in
            RequestMediaCard(result: title, onTap: {
                // Its page could offer the request that is on its way.
                if !model.requests.sending.contains(title.id) { router.openRequestResult(title) }
            })
                .cardWidth(SiloTheme.posterCardWidth * posterSize.scale)
                .tvCardMenu {
                    guard model.offersRequest(title), !model.requests.sending.contains(title.id) else { return [] }
                    return [TVCardMenuAction(
                        title: AppLanguage.string(.requestsActionRequest, locale: locale), systemImage: "plus"
                    ) { onRequest(title) }]
                }
                .onAppear {
                    if index >= model.results.count - 2 * columnCount { onLoadMore() }
                }
        }
        .focusSection()
    }
    #else
    private var minimumHeight: CGFloat { 260 }

    private var grid: some View {
        RequestPosterGrid(results: model.results, onReachEnd: onLoadMore) { card, title in
            card.requestAction(
                isRequesting: model.requests.sending.contains(title.id),
                model.offersRequest(title) ? { onRequest(title) } : nil
            )
        }
    }
    #endif
}
