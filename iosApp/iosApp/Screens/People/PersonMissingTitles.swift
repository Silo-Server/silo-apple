import SwiftUI

/// The movies and series a person is credited on that the library doesn't
/// have, read page by page like a Discover row. Another filter, or opening
/// the view again, starts a new model.
@Observable
@MainActor
final class PersonMissingTitlesModel {
    let filter: PersonMediaFilter
    private(set) var results: [RequestMediaResult] = []
    /// The person's roles on each title, by result ID.
    private(set) var roles: [String: String] = [:]
    private(set) var hasMore = true
    private(set) var isLoading = false
    /// A first page that failed; a later page's failure keeps what loaded.
    private(set) var error: ErrorState?
    private(set) var moreFailed = false
    /// The server refused the list: requests are off, for everyone or for
    /// this viewer.
    private(set) var isRefused = false

    private(set) var requesting: Set<String> = []
    /// Titles whose request may have reached the server. It must not be sent
    /// again; the title's request page reads what happened.
    private var unconfirmed: Set<String> = []
    var requestError: String?

    private let personId: String
    private let api: SiloAPI
    private var cursor: String?
    /// Who the first page was read for. Later pages and requests are sent
    /// for this owner or not at all.
    private var owner: CapturedOrdinaryRequestAuth?

    init(personId: String, filter: PersonMediaFilter, api: SiloAPI) {
        self.personId = personId
        self.filter = filter
        self.api = api
    }

    func loadMore() async {
        guard hasMore, !isLoading else { return }
        isLoading = true
        error = nil
        moreFailed = false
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
                for item in page.items where roles[item.result.id] == nil {
                    roles[item.result.id] = item.roles.joined(separator: ", ")
                    results.append(item.result)
                }
                hasMore = page.nextCursor != nil && page.nextCursor != cursor
                cursor = page.nextCursor
            }
        } catch where cursor != nil && APIv2Error.isCatalogRestart(error) {
            // What the viewer may see changed, so nothing shown counts.
            results = []
            roles = [:]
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
        title.request.requestable && !unconfirmed.contains(title.id)
    }

    /// One tap, no confirmation, as on the request page.
    func request(_ title: RequestMediaResult) async {
        guard offersRequest(title), let owner, requesting.insert(title.id).inserted else { return }
        defer { requesting.remove(title.id) }
        do {
            let record = try await api.createRequest(CreateRequestInput(result: title), owner: owner)
            // Another profile's screens must not hear of this request.
            guard await api.isCurrentOwner(owner) else { return }
            applyRequestUpdate(record)
            RequestsEventBus.shared.publish(record)
        } catch where RequestMutationFailure.isUncertain(error) {
            unconfirmed.insert(title.id)
            requestError = RequestErrorCopy.unconfirmedSubmitMessage
        } catch {
            requestError = RequestErrorCopy.message(for: error)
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
    @Bindable var model: PersonMissingTitlesModel
    /// Reads the first page, the next one, or a failed one again.
    let onLoadMore: () -> Void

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
                isPresented: Binding(get: { model.requestError != nil }, set: { if !$0 { model.requestError = nil } })
            ) {
                Button(.commonDone, role: .cancel) {}
            } message: {
                Text(verbatim: model.requestError ?? "")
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
                if model.isLoading {
                    ProgressView()
                        .tint(.siloOnSurface)
                        .frame(maxWidth: .infinity)
                } else if model.moreFailed {
                    Button(.requestsDiscoverRowLoadMoreFailed, action: onLoadMore)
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

    private func request(_ title: RequestMediaResult) {
        Task { await model.request(title) }
    }

    /// The roles line, or nil when TMDB names none.
    private func roles(_ title: RequestMediaResult) -> String? {
        model.roles[title.id].flatMap { $0.isEmpty ? nil : $0 }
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
            RequestMediaCard(result: title, onTap: { router.openRequestResult(title) })
                .detail(roles(title))
                .cardWidth(SiloTheme.posterCardWidth * posterSize.scale)
                .tvCardMenu {
                    guard model.offersRequest(title), !model.requesting.contains(title.id) else { return [] }
                    return [TVCardMenuAction(
                        title: AppLanguage.string(.requestsActionRequest, locale: locale), systemImage: "plus"
                    ) { request(title) }]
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
            card
                .detail(roles(title))
                .requestAction(
                    isRequesting: model.requesting.contains(title.id),
                    model.offersRequest(title) ? { request(title) } : nil
                )
        }
    }
    #endif
}
