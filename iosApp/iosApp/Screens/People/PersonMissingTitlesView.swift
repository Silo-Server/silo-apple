import SwiftUI

/// Which titles a person page's filmography lists: the library's, or the
/// person's movies and series the library does not have.
enum PersonFilmographyView: String, CaseIterable, Identifiable {
    case library
    case missing

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .library: .personViewInLibrary
        case .missing: .personViewMissing
        }
    }

    /// The toggle needs a server that lists missing titles and a person
    /// linked to TMDB, the source of that list.
    nonisolated static func showsToggle(capabilityAvailable: Bool, tmdbId: String?) -> Bool {
        guard capabilityAvailable, let tmdbId else { return false }
        return !tmdbId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// What the app's requests status (`RequestsFeatureStore`, read from
/// `GET /api/v2/requests/status`) lets the Not in library view do. The
/// titles' own `requests_disabled` reasons cannot tell: a title with an
/// active request never carries one.
enum PersonMissingRequestsAccess: Equatable {
    /// No answer yet: the titles show, and cards neither open nor request.
    case unknown
    /// Requests are off, or this profile may not use them: the titles show
    /// under one note, without the request page or Request.
    case off
    case on

    @MainActor
    init(_ store: RequestsFeatureStore) {
        if !store.isResolved {
            self = .unknown
        } else {
            self = store.isEnabled ? .on : .off
        }
    }
}

/// The Not in library view's list, read page by page as the viewer
/// scrolls, and its one-tap requests.
@Observable
@MainActor
final class PersonMissingTitlesModel {
    /// The titles read so far, and the latest page's envelope.
    private(set) var list: PersonMissingTitles?
    private(set) var isLoading = false
    /// The first page failed: the view offers to try it again.
    private(set) var failed = false
    private(set) var isLoadingMore = false
    /// A later page failed: the titles stay and the grid offers to try it again.
    private(set) var moreFailed = false
    /// Titles with a request on its way to the server.
    private(set) var requesting: Set<String> = []
    /// Titles whose create may have reached the server. The contract marks
    /// a create non-retryable, so Request stays held until a read shows the
    /// title's state (docs/requests-api-v2.md, "Create and cancel").
    private(set) var unconfirmed: Set<String> = []
    /// Why the last Request failed, shown above the grid.
    private(set) var actionError: String?

    /// The credits grid's page size, so both views fill whole rows.
    static let pageSize = 60
    /// The most titles the server returns in one page.
    private static let maxPageSize = 200

    private let api: SiloAPI
    private var loaded: (personId: String, mediaType: RequestMediaType)?
    private var generation = 0
    /// The list started over after the server refused a cursor, and no
    /// later page has loaded since. A second refusal then fails the page
    /// instead of starting over again, so a server that keeps refusing
    /// cannot loop the grid through its first page.
    private var restartedForRefusedCursor = false
    /// The automatic restart after a refused cursor failed. The titles stay
    /// and the grid offers its retry, which starts over from page one
    /// instead of sending the refused cursor again.
    private var restartPending = false

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    var hasMore: Bool { list?.nextCursor != nil }

    /// Loads the first page for `mediaType` unless that list is already
    /// showing. Returns whether a page for the list in view arrived.
    @discardableResult
    func load(personId: String, mediaType: RequestMediaType, force: Bool = false) async -> Bool {
        let isSameList = loaded?.personId == personId && loaded?.mediaType == mediaType
        if !isSameList || force { clearRequestError() }
        guard force || !isSameList || failed else { return false }
        generation += 1
        let current = generation
        // A forced reload of the same list keeps the cards on screen and
        // reads as many titles as they hold, so the grid does not shrink.
        var limit = Self.pageSize
        if isSameList, !failed, let shown = list?.items.count {
            limit = min(max(shown, Self.pageSize), Self.maxPageSize)
        } else {
            list = nil
        }
        if !isSameList {
            restartedForRefusedCursor = false
            restartPending = false
        }
        loaded = (personId, mediaType)
        failed = false
        moreFailed = false
        isLoadingMore = false
        isLoading = true
        do {
            let page = try await api.personMissingTitles(personId: personId, mediaType: mediaType, limit: limit)
            guard current == generation else { return false }
            list = page
            restartPending = false
            unconfirmed.subtract(page.items.map(\.id))
            isLoading = false
            return true
        } catch {
            guard current == generation else { return false }
            if list == nil { failed = true }
            isLoading = false
            return false
        }
    }

    /// Reads the next page, when the grid nears its end or the viewer
    /// retries a failed one.
    func loadMore() async {
        guard let loaded, let list, !isLoading, !isLoadingMore else { return }
        if restartPending {
            await restart(loaded)
            return
        }
        guard let cursor = list.nextCursor else { return }
        let current = generation
        isLoadingMore = true
        moreFailed = false
        do {
            let page = try await api.personMissingTitles(
                personId: loaded.personId, mediaType: loaded.mediaType, limit: Self.pageSize, cursor: cursor
            )
            guard current == generation, var shown = self.list else { return }
            let ids = Set(shown.items.map(\.id))
            let fresh = page.items.filter { !ids.contains($0.id) }
            shown.items += fresh
            shown.page = page.page
            self.list = shown
            restartedForRefusedCursor = false
            // The list pages live, so a page can hold only titles already
            // shown. With no new last card, nothing on screen will ask for
            // the next page: read it now.
            if fresh.isEmpty, let next = shown.nextCursor, next != cursor {
                isLoadingMore = false
                await loadMore()
                return
            }
        } catch where APIv2Error.isCatalogRestart(error) && !restartedForRefusedCursor {
            // The server refused the cursor (invalid_cursor): start over.
            guard current == generation else { return }
            restartedForRefusedCursor = true
            isLoadingMore = false
            await restart(loaded)
            return
        } catch {
            guard current == generation else { return }
            moreFailed = true
        }
        isLoadingMore = false
    }

    /// Starts the list over from page one after the server refused a
    /// cursor. A failed restart keeps the titles and offers the retry. A
    /// restart that leaves more pages reads the next one at once: the grid's
    /// last card can be the same one already on screen, which will not ask
    /// again.
    private func restart(_ loaded: (personId: String, mediaType: RequestMediaType)) async {
        restartPending = false
        let started = generation + 1
        let arrived = await load(personId: loaded.personId, mediaType: loaded.mediaType, force: true)
        // A newer load (a new filter, a reload) owns the list now.
        guard started == generation else { return }
        guard arrived else {
            if list != nil {
                restartPending = true
                moreFailed = true
            }
            return
        }
        if hasMore { await loadMore() }
    }

    /// A failed Request's note belongs to the list it was tried on: a new
    /// filter, view or reload clears it. An unconfirmed request stays
    /// explained while its card is held.
    func clearRequestError() {
        actionError = unconfirmed.isEmpty ? nil : RequestErrorCopy.unconfirmedSubmitMessage
    }

    func isRequesting(_ title: PersonMissingTitle) -> Bool {
        requesting.contains(title.id)
    }

    /// Whether the card may offer Request: not while a create for the title
    /// is unconfirmed.
    func isHeld(_ title: PersonMissingTitle) -> Bool {
        unconfirmed.contains(title.id)
    }

    /// Sends the request in one tap, as the request page's button does.
    func request(_ title: PersonMissingTitle) async {
        let result = title.result
        guard result.request.requestable, !isHeld(title), requesting.insert(title.id).inserted else { return }
        actionError = nil
        defer { requesting.remove(title.id) }
        do {
            let record = try await api.createRequest(CreateRequestInput(
                mediaType: result.mediaType,
                tmdbId: result.tmdbId,
                tvdbId: nil,
                imdbId: nil,
                title: result.title,
                year: result.year,
                overview: result.overview,
                posterPath: result.posterPath,
                backdropPath: result.backdropPath
            ))
            RequestsEventBus.shared.publish(record)
            applyRequestUpdate(record)
        } catch where RequestMutationFailure.isUncertain(error) {
            // Never resend: hold Request until a fresh read shows whether the
            // server created it.
            unconfirmed.insert(title.id)
            actionError = RequestErrorCopy.unconfirmedSubmitMessage
            if !RequestMutationFailure.isOwnerChanged(error) {
                await confirm(title)
            }
        } catch {
            actionError = RequestErrorCopy.message(for: error)
        }
    }

    /// Reads the one title's request state after an uncertain create. It
    /// patches the title wherever it shows and leaves the list alone, so a
    /// filter picked while the create was out keeps its titles. A failed
    /// read keeps the title held.
    private func confirm(_ title: PersonMissingTitle) async {
        let result = title.result
        guard let detail = try? await api.requestsDetail(mediaType: result.mediaType, tmdbId: result.tmdbId) else { return }
        unconfirmed.remove(title.id)
        patchRequest(detail.request, mediaType: result.mediaType, tmdbId: result.tmdbId)
        if unconfirmed.isEmpty, actionError == RequestErrorCopy.unconfirmedSubmitMessage {
            actionError = nil
        }
    }

    /// Bus consumer: a request made here or elsewhere flips its card, and
    /// its record confirms the title's state.
    func applyRequestUpdate(_ record: MediaRequest) {
        patchRequest(RequestState(from: record), mediaType: record.mediaType, tmdbId: record.tmdbId)
        for title in list?.items ?? [] where title.result.mediaType == record.mediaType && title.result.tmdbId == record.tmdbId {
            unconfirmed.remove(title.id)
        }
    }

    func applyTitleState(_ update: RequestTitleStateUpdate) {
        patchRequest(update.request, mediaType: update.mediaType, tmdbId: update.tmdbId)
    }

    private func patchRequest(_ state: RequestState, mediaType: RequestMediaType, tmdbId: Int) {
        guard var list else { return }
        for index in list.items.indices
        where list.items[index].result.mediaType == mediaType && list.items[index].result.tmdbId == tmdbId {
            list.items[index].result.request = state
        }
        self.list = list
    }
}

/// The Not in library grid with its loading, error, unlinked and empty
/// states, and the requests-off note.
struct PersonMissingTitlesSection: View {
    let model: PersonMissingTitlesModel
    let onRetry: () -> Void
    let onRequest: (PersonMissingTitle) -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    private var requestsAccess: PersonMissingRequestsAccess {
        PersonMissingRequestsAccess(RequestsFeatureStore.shared)
    }

    var body: some View {
        content
            .task {
                // Cards stay inert until the status is known; ask for it if
                // no probe has answered this session.
                if !RequestsFeatureStore.shared.isResolved {
                    await RequestsFeatureStore.shared.refresh()
                }
            }
            .onChange(of: RequestsEventBus.shared.lastUpdate) { _, update in
                if let update { model.applyRequestUpdate(update) }
            }
            .onChange(of: RequestsEventBus.shared.lastTitleState) { _, update in
                if let update { model.applyTitleState(update) }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let list = model.list {
            if !list.tmdbLinked || list.items.isEmpty {
                EmptyStateView(
                    icon: list.tmdbLinked ? "checkmark.circle" : "link",
                    title: AppLanguage.string(list.tmdbLinked ? .personMissingEmpty : .personMissingUnlinked, locale: locale)
                )
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: minimumStateHeight)
            } else {
                VStack(alignment: .leading, spacing: noteSpacing) {
                    if requestsAccess == .off {
                        note(AppLanguage.string(.personMissingRequestsOff, locale: locale), isError: false)
                    }
                    if let error = model.actionError {
                        note(error, isError: true)
                    }
                    grid(list.items)
                    nextPageStatus
                }
            }
        } else if model.failed {
            EmptyStateView(
                icon: "exclamationmark.triangle",
                title: AppLanguage.string(.personMissingError, locale: locale)
            ) {
                Button(action: onRetry) {
                    Label(.commonRetry, systemImage: "arrow.clockwise")
                }
                #if !os(tvOS)
                .buttonStyle(.bordered)
                #endif
            }
            .frame(maxWidth: .infinity, minHeight: minimumStateHeight)
        } else {
            loading
        }
    }

    /// Below the grid while a later page loads, or to try a failed one
    /// again, as a Discover row's See all page does.
    @ViewBuilder
    private var nextPageStatus: some View {
        if model.isLoadingMore {
            ProgressView()
                .tint(.siloOnSurface)
                .frame(maxWidth: .infinity)
        } else if model.moreFailed {
            Button(.requestsDiscoverRowLoadMoreFailed, action: loadMore)
                .frame(maxWidth: .infinity)
        }
    }

    private func loadMore() {
        Task { await model.loadMore() }
    }

    private func note(_ text: String, isError: Bool) -> some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: isError ? "exclamationmark.circle" : "info.circle")
        }
        .font(.siloCaption)
        .foregroundColor(isError ? .siloError : .siloSecondaryText)
    }

    private func card(_ title: PersonMissingTitle, width: CGFloat) -> RequestMediaCard {
        let access = requestsAccess
        return RequestMediaCard(result: title.result, progress: title.cardProgress, onTap: {
            if title.opensRequestPage(access) { router.openRequestResult(title.result) }
        })
        .cardWidth(width)
        .detail(title.rolesLine)
        .requestAction(
            title.offersRequest(access) && !model.isHeld(title) ? { onRequest(title) } : nil,
            isRequesting: model.isRequesting(title)
        )
    }

    #if os(tvOS)
    private var minimumStateHeight: CGFloat { 420 }
    private var noteSpacing: CGFloat { 28 }

    private var loading: some View {
        Color.clear.frame(maxWidth: .infinity, minHeight: minimumStateHeight)
    }

    private func grid(_ items: [PersonMissingTitle]) -> some View {
        TVPersonMissingGrid(items: items, hasMore: model.hasMore, onNearEnd: loadMore) { title, width in
            card(title, width: width)
        }
    }
    #else
    private var minimumStateHeight: CGFloat { 260 }
    private var noteSpacing: CGFloat { 12 }

    private var loading: some View {
        RequestPosterGrid(results: [], placeholderCount: 9)
    }

    private func grid(_ items: [PersonMissingTitle]) -> some View {
        RequestPosterGrid(results: items, onReachEnd: loadMore) { title, width in card(title, width: width) }
    }
    #endif
}

#if os(tvOS)
/// Request cards in `TVCatalogGrid`'s rows, asking for the next page as
/// `TVCatalogGrid` does.
private struct TVPersonMissingGrid: View {
    let items: [PersonMissingTitle]
    let hasMore: Bool
    let onNearEnd: () -> Void
    let card: (PersonMissingTitle, CGFloat) -> RequestMediaCard

    @State private var uiCustomization = UICustomizationPreferences.shared

    private let columnSpacing: CGFloat = 40
    private let rowSpacing: CGFloat = 48
    /// `TVCatalogGrid`'s lead: ask for the next page when a card this many
    /// rows from the end appears.
    private let prefetchRowsRemaining = 8

    /// The library grid's columns and poster size, so both views line up.
    private var columnCount: Int {
        AdaptiveColumns.tvPosterCount(standardCount: 6, posterSize: uiCustomization.cardPresentation.posterSize)
    }

    private var cardWidth: CGFloat {
        SiloTheme.posterCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    var body: some View {
        TVCatalogGridRows(
            items: items,
            columnCount: columnCount,
            columnSpacing: columnSpacing,
            rowSpacing: rowSpacing
        ) { index, title in
            card(title, cardWidth)
                .onAppear { onCardAppear(index: index) }
        }
        .focusSection()
    }

    private func onCardAppear(index: Int) {
        guard hasMore, index >= items.count - prefetchRowsRemaining * columnCount else { return }
        onNearEnd()
    }
}
#endif
