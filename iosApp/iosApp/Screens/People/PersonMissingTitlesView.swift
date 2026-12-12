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

/// What the requests status lets the Not in library view do. The app's
/// status (`RequestsFeatureStore`, from `GET /api/v2/requests/status`)
/// decides, read again with every first page: a title with an active
/// request never carries `requests_disabled`, so the titles alone cannot
/// tell. A title that does carry it overrides a cached "on" until the
/// status agrees, since the request page would answer 409.
struct PersonMissingRequestsAccess {
    /// Cards open the request page and may offer Request. False until the
    /// status is known.
    let isUsable: Bool
    /// One note above the titles says requests are turned off. Only the
    /// server's switch shows it; a status unavailable for another reason
    /// (not configured) keeps cards inert without a note that would be
    /// untrue.
    let showsOffNote: Bool

    @MainActor
    init(features: RequestsFeatureStore, list: PersonMissingTitles?) {
        let listSaysOff = list?.items.contains {
            $0.result.request.reason == RequestState.requestsDisabledReason
        } ?? false
        isUsable = features.isEnabled && !listSaysOff
        showsOffNote = (features.isResolved && features.isSwitchedOff) || listSaysOff
    }

    var opensRequestPage: Bool { isUsable }

    func offersRequest(for title: PersonMissingTitle) -> Bool {
        isUsable && title.result.request.requestable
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
    private(set) var unconfirmed: Set<String> = [] {
        didSet { heldSince = heldSince.filter { unconfirmed.contains($0.key) } }
    }
    /// Why the last Request failed, shown above the grid.
    private(set) var actionError: String?

    /// Explains held cards, while the list in view shows one.
    var heldNote: String? {
        guard !unconfirmed.isEmpty, list?.items.contains(where: { unconfirmed.contains($0.id) }) == true else {
            return nil
        }
        return RequestErrorCopy.unconfirmedSubmitMessage
    }

    /// The credits grid's page size, so both views fill whole rows.
    static let pageSize = 60
    /// The most titles the server returns in one page.
    private static let maxPageSize = 200

    private let api: SiloAPI
    private let features: RequestsFeatureStore
    /// One person's list for one type filter.
    private struct ListKey: Equatable {
        let personId: String
        let mediaType: RequestMediaType
    }

    private var loaded: ListKey?
    /// Counts `leftView()` calls, so a tap can tell the grid it was made on
    /// is still on screen.
    private var viewEpoch = 0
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
    /// Cursors read for the list in view, and how many pages in a row added
    /// no new title. Reading on past such pages stops at a cursor already
    /// read (the one just sent included) or after `maxEmptyPagesInARow`,
    /// and offers the retry.
    private var readCursors: Set<String> = []
    private var emptyPagesInARow = 0
    private static let maxEmptyPagesInARow = 3

    /// Request states changed here (a request, its confirmation, another
    /// page's update) and holds placed, numbered as they happen. A list read
    /// that started before one keeps it when it lands rather than bringing
    /// back the state from before it.
    private var mutationRevision = 0
    private var mutatedStates: [String: (revision: Int, state: RequestState)] = [:]
    private var heldSince: [String: Int] = [:]

    /// The viewer's finished downloads being read for a tap. Taps made
    /// while it runs share it.
    private var ownActiveRead: Task<[MediaRequest], Error>?

    init(api: SiloAPI = .shared, features: RequestsFeatureStore = .shared) {
        self.api = api
        self.features = features
    }

    var hasMore: Bool { list?.nextCursor != nil }

    /// Apple TV's grid asks for the next page when a card in the last few
    /// rows appears, but not from the first row of a longer list: each page
    /// costs the server TMDB lookups, so a first page should not fetch the
    /// second before the viewer scrolls. A list that fits in one row (a
    /// short page the server ended early) asks from its last card, the only
    /// way on.
    nonisolated static func asksForNextPage(atIndex index: Int, itemCount: Int, columnCount: Int,
                                            hasMore: Bool) -> Bool {
        guard hasMore else { return false }
        if itemCount <= columnCount { return index == itemCount - 1 }
        let leadRows = 3
        return index >= columnCount && index >= itemCount - leadRows * columnCount
    }

    var requestsAccess: PersonMissingRequestsAccess {
        PersonMissingRequestsAccess(features: features, list: list)
    }

    /// Loads the first page for `mediaType` unless that list is already
    /// showing. Returns whether a page for the list in view arrived.
    @discardableResult
    func load(personId: String, mediaType: RequestMediaType, force: Bool = false) async -> Bool {
        await loadFirstPage(personId: personId, mediaType: mediaType, force: force, restarting: false)
    }

    /// `restarting` is the automatic restart after a refused cursor. Every
    /// other first page (a new filter, a reload) is one the viewer started,
    /// and gets its own automatic restart.
    private func loadFirstPage(personId: String, mediaType: RequestMediaType, force: Bool,
                               restarting: Bool) async -> Bool {
        let key = ListKey(personId: personId, mediaType: mediaType)
        let isSameList = loaded == key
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
        if !restarting { restartedForRefusedCursor = false }
        if !isSameList { restartPending = false }
        loaded = key
        failed = false
        moreFailed = false
        isLoadingMore = false
        isLoading = true
        // The requests status is read with every first page: a cached answer
        // can predate an admin's change, and an unknown one keeps cards
        // inert until a read succeeds.
        async let statusRead: Void = features.refresh()
        let startedAt = mutationRevision
        let read = try? await api.personMissingTitles(personId: personId, mediaType: mediaType, limit: limit)
        await statusRead
        guard current == generation else { return false }
        isLoading = false
        guard var page = read else {
            if list == nil { failed = true }
            return false
        }
        page.items = settled(page.items, readStartedAt: startedAt)
        list = page
        restartPending = false
        readCursors = []
        emptyPagesInARow = 0
        return true
    }

    /// Titles from a list read, with the request states changed here since
    /// the read started kept over the server's older answer. The read
    /// confirms the holds placed before it started.
    private func settled(_ items: [PersonMissingTitle], readStartedAt revision: Int) -> [PersonMissingTitle] {
        items.map { item in
            var item = item
            if let mutated = mutatedStates[item.id], mutated.revision > revision {
                item.result.request = mutated.state
            }
            if let held = heldSince[item.id], held <= revision {
                unconfirmed.remove(item.id)
            }
            return item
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
        readCursors.insert(cursor)
        let current = generation
        isLoadingMore = true
        moreFailed = false
        let startedAt = mutationRevision
        do {
            let page = try await api.personMissingTitles(
                personId: loaded.personId, mediaType: loaded.mediaType, limit: Self.pageSize, cursor: cursor
            )
            guard current == generation, var shown = self.list else { return }
            let ids = Set(shown.items.map(\.id))
            let fresh = settled(page.items, readStartedAt: startedAt).filter { !ids.contains($0.id) }
            shown.items += fresh
            shown.page = page.page
            self.list = shown
            restartedForRefusedCursor = false
            // The list pages live, so a page can hold only titles already
            // shown. With no new last card, nothing on screen will ask for
            // the next page: read it now, within bounds.
            if !fresh.isEmpty {
                emptyPagesInARow = 0
            } else if let next = shown.nextCursor {
                emptyPagesInARow += 1
                if readCursors.contains(next) || emptyPagesInARow >= Self.maxEmptyPagesInARow {
                    emptyPagesInARow = 0
                    moreFailed = true
                } else {
                    isLoadingMore = false
                    await loadMore()
                    return
                }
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
    private func restart(_ loaded: ListKey) async {
        restartPending = false
        let started = generation + 1
        let arrived = await loadFirstPage(personId: loaded.personId, mediaType: loaded.mediaType, force: true,
                                          restarting: true)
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

    /// The grid left the screen: the viewer switched view or left the page.
    /// It clears the request error, and a tap still reading the viewer's
    /// own requests no longer opens a request page.
    func leftView() {
        viewEpoch += 1
        clearRequestError()
    }

    /// A failed Request's note belongs to the list it was tried on: a new
    /// filter, view, reload or request clears it. Held cards keep their own
    /// note (`heldNote`).
    func clearRequestError() {
        actionError = nil
    }

    func isRequesting(_ title: PersonMissingTitle) -> Bool {
        requesting.contains(title.id)
    }

    /// Whether the card may offer Request: not while a create for the title
    /// is unconfirmed.
    func isHeld(_ title: PersonMissingTitle) -> Bool {
        unconfirmed.contains(title.id)
    }

    /// Whether the poster opens the request page. Not while the title's
    /// create is out or held: the page would offer Request again from the
    /// stale card.
    func opensRequestPage(_ title: PersonMissingTitle, access: PersonMissingRequestsAccess) -> Bool {
        access.opensRequestPage && !isHeld(title) && !isRequesting(title)
    }

    /// Whether the card offers its one-tap Request.
    func offersRequest(_ title: PersonMissingTitle, access: PersonMissingRequestsAccess) -> Bool {
        access.offersRequest(for: title) && !isHeld(title)
    }

    /// What a one-tap Request did.
    enum RequestOutcome: Equatable {
        /// Sent, held, failed with a note, or settled from the viewer's
        /// own records.
        case handled
        /// A transient failure kept the viewer's own records from being
        /// read while the list stayed in view, so nothing was sent. The
        /// request page decides with its own reads.
        case opensRequestPage
    }

    /// Sends the request in one tap, as the request page's button does.
    /// First it reads the viewer's finished downloads still waiting on the
    /// library and decides as the request page does, so such a title shows
    /// as on its way instead of being sent again. The list's own state, the
    /// title detail and the server's duplicate check all leave that request
    /// out; a pending or downloading one already makes the card
    /// unrequestable. An uncertain create is still confirmed from the
    /// detail, which shows a fresh pending request.
    @discardableResult
    func request(_ title: PersonMissingTitle) async -> RequestOutcome {
        let result = title.result
        guard result.request.requestable, !isHeld(title), requesting.insert(title.id).inserted else { return .handled }
        clearRequestError()
        let sentFrom = loaded
        let tappedIn = viewEpoch
        defer { requesting.remove(title.id) }
        let mine: [MediaRequest]
        do {
            mine = try await readOwnActiveRequests()
        } catch {
            // A refusal (requests off, no permission), an owner change or a
            // cancellation is not something the request page can fix: the
            // requests status re-probe updates the cards and note. Nor does a
            // page open over a list the viewer has left.
            guard Self.isTransient(error), loaded == sentFrom, viewEpoch == tappedIn else { return .handled }
            return .opensRequestPage
        }
        let own = RequestDetailCache.currentRecord(
            among: mine.filter { $0.mediaType == result.mediaType && $0.tmdbId == result.tmdbId }
        )
        if let own, RequestDisplayState.active(own) != nil {
            patchRequest(RequestState(from: own), mediaType: result.mediaType, tmdbId: result.tmdbId)
            return .handled
        }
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
            mutationRevision += 1
            unconfirmed.insert(title.id)
            heldSince[title.id] = mutationRevision
            if !RequestMutationFailure.isOwnerChanged(error) {
                await confirm(title)
            }
        } catch {
            if Self.isConflict(error) { await settleConflict(title) }
            // The note belongs to the list the title was tapped on.
            if loaded == sentFrom {
                actionError = RequestErrorCopy.message(for: error)
            }
        }
        return .handled
    }

    private static func isConflict(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.identifier == "conflict"
    }

    /// The server refused the create because the title is already requested
    /// or in the library. The card shows what the title's detail says, or,
    /// when the detail still calls it requestable or cannot be read, the
    /// title as in the library: a series the library holds under the same
    /// TVDB ID but another TMDB ID reads as missing and requestable, and
    /// the create is refused every time.
    private func settleConflict(_ title: PersonMissingTitle) async {
        let result = title.result
        var state = RequestState(status: nil, state: .available, requestable: false,
                                 reason: "already_available", requestId: nil)
        if let detail = try? await api.requestsDetail(mediaType: result.mediaType, tmdbId: result.tmdbId),
           !detail.request.requestable {
            state = detail.request
        }
        patchRequest(state, mediaType: result.mediaType, tmdbId: result.tmdbId)
    }

    private func readOwnActiveRequests() async throws -> [MediaRequest] {
        if let ownActiveRead { return try await ownActiveRead.value }
        let read = Task { try await api.myCompletedActiveRequests() }
        ownActiveRead = read
        defer { ownActiveRead = nil }
        return try await read.value
    }

    private static func isTransient(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            return false
        }
        if case HTTPError.network(let underlying, _) = error, (underlying as? URLError)?.code == .cancelled {
            return false
        }
        if case .ownerChanged = APIv2MutationOutcome(error) { return false }
        if RequestsFeatureStore.shouldReprobe(after: error) || RequestMutationFailure.isOwnerChanged(error) {
            return false
        }
        switch error {
        case APIv2Error.httpStatus(let status), HTTPError.http(let status, _) where status == 401 || status == 403:
            return false
        default:
            return true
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
    }

    /// Bus consumer: a request made here or elsewhere flips its card, and
    /// its record confirms the title's state.
    func applyRequestUpdate(_ record: MediaRequest) {
        patchRequest(RequestState(from: record), mediaType: record.mediaType, tmdbId: record.tmdbId)
        // Released even when another filter is in view: the hold is the
        // title's, not the list's.
        unconfirmed.remove(Self.titleId(mediaType: record.mediaType, tmdbId: record.tmdbId))
    }

    func applyTitleState(_ update: RequestTitleStateUpdate) {
        patchRequest(update.request, mediaType: update.mediaType, tmdbId: update.tmdbId)
    }

    /// A title's `PersonMissingTitle.id`.
    private static func titleId(mediaType: RequestMediaType, tmdbId: Int) -> String {
        "\(mediaType.rawValue):\(tmdbId)"
    }

    private func patchRequest(_ state: RequestState, mediaType: RequestMediaType, tmdbId: Int) {
        mutationRevision += 1
        mutatedStates[Self.titleId(mediaType: mediaType, tmdbId: tmdbId)] = (mutationRevision, state)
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
    let onRequest: (PersonMissingTitle) async -> PersonMissingTitlesModel.RequestOutcome

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        content
            // Felt at the card that was tapped, as on the request page: the
            // note can sit above a grid scrolled far down.
            .sensoryFeedback(trigger: model.actionError) { _, message in message == nil ? nil : .error }
            .sensoryFeedback(trigger: model.unconfirmed) { old, new in new.count > old.count ? .warning : nil }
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
                // Read once per render: it scans the whole list.
                let access = model.requestsAccess
                VStack(alignment: .leading, spacing: noteSpacing) {
                    if access.showsOffNote {
                        note(AppLanguage.string(.personMissingRequestsOff, locale: locale), isError: false)
                    }
                    if let held = model.heldNote {
                        note(held, isError: true)
                    }
                    if let error = model.actionError {
                        note(error, isError: true)
                    }
                    grid(list.items, access: access)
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

    private func request(_ title: PersonMissingTitle) {
        Task {
            if await onRequest(title) == .opensRequestPage { router.openRequestResult(title.result) }
        }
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

    private func card(_ title: PersonMissingTitle, width: CGFloat, access: PersonMissingRequestsAccess) -> RequestMediaCard {
        RequestMediaCard(result: title.result, progress: title.cardProgress, onTap: {
            if model.opensRequestPage(title, access: access) { router.openRequestResult(title.result) }
        })
        .cardWidth(width)
        .detail(title.rolesLine)
        .requestAction(
            model.offersRequest(title, access: access) ? { request(title) } : nil,
            isRequesting: model.isRequesting(title)
        )
    }

    #if os(tvOS)
    private var minimumStateHeight: CGFloat { 420 }
    private var noteSpacing: CGFloat { 28 }

    private var loading: some View {
        Color.clear.frame(maxWidth: .infinity, minHeight: minimumStateHeight)
    }

    private func grid(_ items: [PersonMissingTitle], access: PersonMissingRequestsAccess) -> some View {
        TVPersonMissingGrid(items: items, hasMore: model.hasMore, onNearEnd: loadMore) { title, width in
            card(title, width: width, access: access)
        }
    }
    #else
    private var minimumStateHeight: CGFloat { 260 }
    private var noteSpacing: CGFloat { 12 }

    private var loading: some View {
        RequestPosterGrid(results: [], placeholderCount: 9)
    }

    private func grid(_ items: [PersonMissingTitle], access: PersonMissingRequestsAccess) -> some View {
        RequestPosterGrid(results: items, onReachEnd: loadMore) { title, width in card(title, width: width, access: access) }
    }
    #endif
}
