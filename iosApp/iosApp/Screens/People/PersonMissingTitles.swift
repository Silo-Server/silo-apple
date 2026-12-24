import SwiftUI

/// Requests sent from a person page's cards. The page keeps one for every
/// list it opens, so another filter can't offer a title again while its
/// request is on the way or unconfirmed.
@Observable
@MainActor
final class PersonTitleRequests {
    fileprivate(set) var sending: Set<String> = []
    /// Titles whose request may have reached the server. It must not be sent
    /// again; the title's request page reads what happened.
    fileprivate(set) var unconfirmed: Set<String> = []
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
    private var seen: Set<String> = []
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
                let page = try await api.personMissingTitles(
                    personId: personId, mediaType: filter.requestMediaType, cursor: cursor, owner: owner
                )
                results += page.items.filter { seen.insert($0.id).inserted }
                moreFailed = false
                hasMore = page.nextCursor != nil && page.nextCursor != cursor
                cursor = page.nextCursor
            }
        } catch where cursor != nil && APIv2Error.isCatalogRestart(error) {
            // What the viewer may see changed, so nothing shown counts.
            results = []
            seen = []
            cursor = nil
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
        title.request.requestable && !requests.unconfirmed.contains(title.id)
    }

    /// One tap, no confirmation, as on the request page.
    func request(_ title: RequestMediaResult) async {
        guard offersRequest(title), let owner, requests.sending.insert(title.id).inserted else { return }
        defer { requests.sending.remove(title.id) }
        do {
            let record = try await api.createRequest(CreateRequestInput(result: title), owner: owner)
            // Another profile's screens must not hear of this request.
            guard await api.isCurrentOwner(owner) else { return }
            applyRequestUpdate(record)
            RequestsEventBus.shared.publish(record)
        } catch where RequestMutationFailure.isUncertain(error) {
            requests.unconfirmed.insert(title.id)
            requests.error = RequestErrorCopy.unconfirmedSubmitMessage
            // Its request page must not offer Request from this card either.
            if await api.isCurrentOwner(owner) {
                RequestsEventBus.shared.requestTitleRefresh(.init(mediaType: title.mediaType, tmdbId: title.tmdbId))
            }
        } catch where RequestsFeatureStore.shouldReprobe(after: error) {
            isRefused = true
        } catch {
            requests.error = RequestErrorCopy.message(for: error)
        }
    }

    func applyRequestUpdate(_ record: MediaRequest) {
        results.applyRequestUpdate(record)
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
            .onChange(of: RequestsEventBus.shared.lastUpdate) { _, update in
                if let update { model.applyRequestUpdate(update) }
            }
            .onChange(of: RequestsEventBus.shared.lastTitleState) { _, update in
                if let update { model.applyTitleState(update) }
            }
            .alert(
                Text(.requestsDetailTitleFailed),
                isPresented: Binding(get: { model.requests.error != nil }, set: { if !$0 { model.requests.error = nil } })
            ) {
                Button(.commonDone, role: .cancel) {}
            } message: {
                Text(verbatim: model.requests.error ?? "")
            }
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
