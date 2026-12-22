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
/// tell. A title that does carry it overrides an "on" status, since the
/// request page would answer 409, until the list is read again: a fresh
/// "on" status reads it again (`reloadIfRequestsTurnedOn()`).
struct PersonMissingRequestsAccess {
    /// Cards open the request page and may offer Request. False until the
    /// status is known.
    let isUsable: Bool
    /// One note above the titles says requests are turned off. Only the
    /// server's switch shows it; a status unavailable for another reason
    /// (not configured) keeps cards inert without a note that would be
    /// untrue.
    let showsOffNote: Bool

    /// `refreshFailed`: the titles on screen could not be read again, so
    /// their request states may be stale. Cards stay inert and no note
    /// repeats what they said. `revalidating`: the page is reading the
    /// capability and the status again for a list it shows again, and the
    /// cards stay inert until both answered.
    @MainActor
    init(features: RequestsFeatureStore, list: PersonMissingTitles?, refreshFailed: Bool = false,
         revalidating: Bool = false) {
        let listSaysOff = list?.items.contains {
            $0.result.request.reason == RequestState.requestsDisabledReason
        } ?? false
        isUsable = features.isEnabled && !listSaysOff && !refreshFailed && !revalidating
        showsOffNote = !refreshFailed && ((features.isResolved && features.isSwitchedOff) || listSaysOff)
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
    /// A refresh of the list on screen failed. Its titles stay, but their
    /// request states may be stale (a requests-off reason read before
    /// requests turned on), so the cards stay inert and the view offers to
    /// try again instead of repeating the old note.
    private(set) var refreshFailed = false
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
    private let api: SiloAPI
    private let features: RequestsFeatureStore
    /// One person's list for one type filter.
    private struct ListKey: Equatable {
        let personId: String
        let mediaType: RequestMediaType
    }

    private var loaded: ListKey?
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
    private var mutatedStates: [String: (revision: Int, patch: TitlePatch)] = [:]

    /// What a request, a confirmation or a detail read changes on a card.
    /// Only a detail read knows the title's place in the library.
    private struct TitlePatch {
        let request: RequestState
        var library: (availability: RequestAvailability, contentId: String?)?
        /// Also kept over later list reads that call the title requestable:
        /// a title shown in the library after a refused create, which the
        /// server keeps listing as missing and requestable. A later read
        /// with another state (requested, requests turned off) still shows.
        var keepsOverRequestableReads = false

        func apply(to result: inout RequestMediaResult) {
            result.request = request
            if let library {
                result.availability = library.availability
                result.libraryContentId = library.contentId
            }
        }
    }
    private var heldSince: [String: Int] = [:]

    /// The owner (account, profile, credentials) of the read that displayed
    /// the list. Later pages, Request, its detail reads and the poster's
    /// request page act for this owner only (docs/native-api-v2.md,
    /// "Displayed reads authorize card actions"); once it is no longer the
    /// current one, the model forgets the list instead.
    private var owner: CapturedOrdinaryRequestAuth?

    /// The page's re-read of the capability and the status for the list it
    /// shows again (`beginRevalidation()`); the cards stay inert meanwhile.
    private var revalidationsStarted = 0
    private var activeRevalidation: Int?
    var isRevalidating: Bool { activeRevalidation != nil }

    /// Called after the server refused the list to this profile (403) and
    /// the list was dropped: the page hides the view and asks again.
    var onAccessLost: (@MainActor () async -> Void)?

    /// Request changes published anywhere in the app. The model observes
    /// them for its whole life, the person page's, so a change made while
    /// In library shows still reaches the list kept for Not in library.
    private let bus: RequestsEventBus
    /// The bus values already seen. A model starts from the values on the
    /// bus: a change published before its list was read is in that read.
    private var seenUpdate: MediaRequest?
    private var seenTitleState: RequestTitleStateUpdate?

    init(api: SiloAPI = .shared, features: RequestsFeatureStore = .shared, bus: RequestsEventBus = .shared) {
        self.api = api
        self.features = features
        self.bus = bus
        seenUpdate = bus.lastUpdate
        seenTitleState = bus.lastTitleState
        observeRequestChanges()
    }

    private func observeRequestChanges() {
        let (update, titleState) = withObservationTracking {
            (bus.lastUpdate, bus.lastTitleState)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRequestChanges() }
        }
        if let update, update != seenUpdate { applyRequestUpdate(update) }
        if let titleState, titleState != seenTitleState { applyTitleState(titleState) }
        seenUpdate = update
        seenTitleState = titleState
    }

    /// Reads the list again when its titles were read while requests were
    /// off and the status now says they are on: the titles' own
    /// `requests_disabled` would keep the note and inert cards otherwise.
    /// Returns whether a page arrived.
    @discardableResult
    func reloadIfRequestsTurnedOn() async -> Bool {
        guard features.isEnabled, !isLoading, let loaded,
              list?.items.contains(where: { $0.result.request.reason == RequestState.requestsDisabledReason }) == true
        else { return false }
        return await loadFirstPage(personId: loaded.personId, mediaType: loaded.mediaType, force: true,
                                   restarting: false)
    }

    /// Whether this person's list for `mediaType` has been read and shows.
    func shows(personId: String, mediaType: RequestMediaType) -> Bool {
        loaded == ListKey(personId: personId, mediaType: mediaType) && list != nil
    }

    /// The list read says there is nothing to show (no titles, or a person
    /// without a TMDB link), and no failed refresh makes that answer stale.
    var showsEmptyState: Bool {
        guard let list, !refreshFailed else { return false }
        return !list.tmdbLinked || list.items.isEmpty
    }

    /// Keeps the cards inert while the page reads the capability and the
    /// status again for the list it shows again. Returns the token that
    /// ends it.
    func beginRevalidation() -> Int {
        revalidationsStarted &+= 1
        activeRevalidation = revalidationsStarted
        return revalidationsStarted
    }

    /// Ends the revalidation `token` started. False when a later one, a new
    /// first page or a dropped list took over: its answer then frees no card.
    func endRevalidation(_ token: Int) -> Bool {
        guard activeRevalidation == token else { return false }
        activeRevalidation = nil
        return true
    }

    /// Whether `owner` is still the owner of the displayed list: an answer
    /// to a read or create made for another one is dropped
    /// (docs/native-api-v2.md, "Displayed reads authorize card actions").
    private func isOwner(_ owner: CapturedOrdinaryRequestAuth) -> Bool {
        self.owner?.sameCredentialIdentity(as: owner) == true
    }

    /// Whether the owner of the displayed list is still the current one.
    /// When it is not, the list is forgotten: its cards act for nobody.
    func ownerIsCurrent() async -> Bool {
        guard let owner else { return false }
        if await api.isCurrentOwner(owner) { return true }
        invalidate()
        return false
    }

    /// Forgets the list and everything done to it, for an owner that is no
    /// longer the current one, and offers Retry: it reads the list for the
    /// current owner.
    private func invalidate() {
        drop()
        owner = nil
        unconfirmed = []
        mutatedStates = [:]
        failed = true
    }

    private static func isOwnerChange(_ error: Error) -> Bool {
        switch error {
        case HTTPError.authorityChanged, HTTPError.requestIdentityChanged: true
        default: false
        }
    }

    /// Forgets the list, for a profile that may no longer read it. Reads
    /// still out are discarded when they land.
    func drop() {
        generation += 1
        list = nil
        loaded = nil
        failed = false
        refreshFailed = false
        moreFailed = false
        isLoading = false
        isLoadingMore = false
        restartPending = false
        readCursors = []
        emptyPagesInARow = 0
        activeRevalidation = nil
        clearRequestError()
    }

    private static func isAccessRefusal(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.problem(let problem): problem.status == 403
        case APIv2Error.httpStatus(403): true
        default: false
        }
    }

    private func loseAccess() async {
        drop()
        await onAccessLost?()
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
        PersonMissingRequestsAccess(features: features, list: list, refreshFailed: refreshFailed,
                                    revalidating: isRevalidating)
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
        guard force || !isSameList || failed || refreshFailed else {
            // Coming back to a list already shown still reads the requests
            // status: it may have changed while the list was out of view.
            await features.refresh()
            return await reloadIfRequestsTurnedOn()
        }
        generation += 1
        let current = generation
        // This read brings its own status and access answers.
        activeRevalidation = nil
        // A forced reload of the same list keeps the cards on screen until
        // the first page replaces them, as the library credits do: each
        // title can cost the server TMDB lookups, so it reads one page.
        if !isSameList || failed {
            list = nil
            refreshFailed = false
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
        let readOwner = await api.captureOrdinaryRequestAuth()
        var read: PersonMissingTitles?
        var failure: Error?
        do {
            guard let readOwner else { throw HTTPError.requestIdentityChanged }
            read = try await api.personMissingTitles(personId: personId, mediaType: mediaType, limit: Self.pageSize,
                                                     auth: readOwner)
        } catch {
            failure = error
        }
        await statusRead
        guard current == generation else { return false }
        if let failure, Self.isOwnerChange(failure) {
            invalidate()
            return false
        }
        if let failure, Self.isAccessRefusal(failure) {
            await loseAccess()
            return false
        }
        isLoading = false
        guard var page = read else {
            if list == nil { failed = true } else if !restarting { refreshFailed = true }
            return false
        }
        refreshFailed = false
        if let owner, let readOwner, !owner.sameCredentialIdentity(as: readOwner) {
            // Read for another owner: nothing done for the old one applies.
            unconfirmed = []
            mutatedStates = [:]
        }
        owner = readOwner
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
            if let mutated = mutatedStates[item.id],
               mutated.revision > revision || (mutated.patch.keepsOverRequestableReads && item.result.request.requestable) {
                mutated.patch.apply(to: &item.result)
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
        // After a failed refresh the cursor belongs to titles that may be
        // stale: Retry reads the first page instead.
        guard let loaded, let list, !isLoading, !isLoadingMore, !refreshFailed else { return }
        if restartPending {
            await restart(loaded)
            return
        }
        guard let cursor = list.nextCursor, let owner else { return }
        readCursors.insert(cursor)
        let current = generation
        isLoadingMore = true
        moreFailed = false
        let startedAt = mutationRevision
        do {
            let page = try await api.personMissingTitles(
                personId: loaded.personId, mediaType: loaded.mediaType, limit: Self.pageSize, cursor: cursor,
                auth: owner
            )
            guard current == generation, var shown = self.list else { return }
            let read = settled(page.items, readStartedAt: startedAt)
            // The list pages live, so a title already shown can come back.
            // Its card stays where it is, with the newer request state (a
            // held title's confirmation among them).
            let positions = Dictionary(shown.items.indices.map { (shown.items[$0].id, $0) }) { first, _ in first }
            for item in read {
                if let index = positions[item.id] { shown.items[index].result = item.result }
            }
            let fresh = read.filter { positions[$0.id] == nil }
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
            if Self.isOwnerChange(error) {
                invalidate()
                return
            }
            if Self.isAccessRefusal(error) {
                await loseAccess()
                return
            }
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
    /// create is out or held, nor for a card shown in the library with no
    /// library item to open: the page would offer Request again from the
    /// stale card.
    func opensRequestPage(_ title: PersonMissingTitle, access: PersonMissingRequestsAccess) -> Bool {
        access.opensRequestPage && !isHeld(title) && !isRequesting(title) && !Self.isInLibraryWithoutItem(title.result)
    }

    private static func isInLibraryWithoutItem(_ result: RequestMediaResult) -> Bool {
        guard let state = RequestDisplayState(availability: result.availability, request: result.request),
              state == .inLibrary else { return false }
        return state.libraryItemToOpen(contentId: result.libraryContentId) == nil
    }

    /// Whether the card offers its one-tap Request.
    func offersRequest(_ title: PersonMissingTitle, access: PersonMissingRequestsAccess) -> Bool {
        access.offersRequest(for: title) && !isHeld(title)
    }

    /// Sends the request in one tap, as the request page's button does.
    /// The server's duplicate check decides whether the title can still be
    /// requested.
    func request(_ title: PersonMissingTitle) async {
        let result = title.result
        guard result.request.requestable, !isHeld(title), requesting.insert(title.id).inserted else { return }
        clearRequestError()
        let sentFrom = loaded
        defer { requesting.remove(title.id) }
        // The list was read for one owner; a create never goes out for
        // another (a profile switched since).
        guard let owner, await ownerIsCurrent() else { return }
        let outcome: Result<MediaRequest, Error>
        do {
            outcome = .success(try await api.createRequest(CreateRequestInput(
                mediaType: result.mediaType,
                tmdbId: result.tmdbId,
                tvdbId: nil,
                imdbId: nil,
                title: result.title,
                year: result.year,
                overview: result.overview,
                posterPath: result.posterPath,
                backdropPath: result.backdropPath
            ), auth: owner))
        } catch {
            outcome = .failure(error)
        }
        // A list read for another owner since then shows that owner's cards
        // and request state: the answer, and any publication of it, belongs
        // to the owner the create went out for (docs/native-api-v2.md,
        // "Displayed reads authorize card actions").
        guard isOwner(owner) else { return }
        switch outcome {
        case .success(let record):
            bus.publish(record)
            seenUpdate = record
            applyRequestUpdate(record)
        case .failure(let error) where RequestMutationFailure.isUncertain(error):
            // Never resend: hold Request until a fresh read shows whether the
            // server created it.
            mutationRevision += 1
            unconfirmed.insert(title.id)
            heldSince[title.id] = mutationRevision
            if !RequestMutationFailure.isOwnerChanged(error) {
                await confirm(title, owner: owner)
            }
        case .failure(let error):
            if RequestMutationFailure.isCreateConflict(error) { await settleConflict(title, owner: owner) }
            // The note belongs to the list the title was tapped on, for the
            // owner it was read for.
            if loaded == sentFrom, isOwner(owner) {
                actionError = RequestErrorCopy.message(for: error)
            }
        }
    }

    /// The server refused the create because the title is already requested
    /// or in the library. The card shows what the title's detail says. A
    /// detail that finds the library item, or still calls the title
    /// requestable (shown as in the library), is kept over later reads that
    /// call it requestable: a series the library holds under the same TVDB
    /// ID but another TMDB ID reads as missing and requestable, and the
    /// create is refused every time. Without a detail the card only stops
    /// offering Request until the next read: the conflict alone does not say
    /// which of the two it is.
    private func settleConflict(_ title: PersonMissingTitle, owner: CapturedOrdinaryRequestAuth) async {
        let result = title.result
        guard let detail = await showDetail(of: result, owner: owner) else {
            guard isOwner(owner) else { return }
            patchRequest(RequestState(status: nil, state: nil, requestable: false, reason: nil, requestId: nil),
                         mediaType: result.mediaType, tmdbId: result.tmdbId)
            return
        }
        guard detail.request.requestable else {
            if detail.libraryContentId != nil {
                patch(TitlePatch(request: detail.request, library: (detail.availability, detail.libraryContentId),
                                 keepsOverRequestableReads: true),
                      mediaType: result.mediaType, tmdbId: result.tmdbId)
            }
            return
        }
        let inLibrary = RequestState(status: nil, state: .available, requestable: false,
                                     reason: "already_available", requestId: nil)
        patch(TitlePatch(request: inLibrary, keepsOverRequestableReads: true),
              mediaType: result.mediaType, tmdbId: result.tmdbId)
    }

    /// Reads the title's detail and shows it on the card wherever it
    /// shows: its request state, and whether and as what the library holds
    /// it. Nil when the read failed or another owner's list shows by then.
    private func showDetail(of result: RequestMediaResult,
                            owner: CapturedOrdinaryRequestAuth) async -> RequestMediaDetail? {
        guard let detail = try? await api.requestsDetail(mediaType: result.mediaType, tmdbId: result.tmdbId,
                                                         auth: owner),
              isOwner(owner)
        else {
            return nil
        }
        patch(TitlePatch(request: detail.request, library: (detail.availability, detail.libraryContentId)),
              mediaType: result.mediaType, tmdbId: result.tmdbId)
        return detail
    }

    /// Reads the one title's request state after an uncertain create. It
    /// patches the title wherever it shows and leaves the list alone, so a
    /// filter picked while the create was out keeps its titles. A failed
    /// read keeps the title held.
    private func confirm(_ title: PersonMissingTitle, owner: CapturedOrdinaryRequestAuth) async {
        guard await showDetail(of: title.result, owner: owner) != nil else { return }
        unconfirmed.remove(title.id)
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
        patch(TitlePatch(request: state), mediaType: mediaType, tmdbId: tmdbId)
    }

    private func patch(_ patch: TitlePatch, mediaType: RequestMediaType, tmdbId: Int) {
        mutationRevision += 1
        mutatedStates[Self.titleId(mediaType: mediaType, tmdbId: tmdbId)] = (mutationRevision, patch)
        guard var list else { return }
        for index in list.items.indices
        where list.items[index].result.mediaType == mediaType && list.items[index].result.tmdbId == tmdbId {
            patch.apply(to: &list.items[index].result)
        }
        self.list = list
    }
}

/// The Not in library grid with its loading, error, unlinked and empty
/// states, and the requests-off note.
struct PersonMissingTitlesSection: View {
    let model: PersonMissingTitlesModel
    let onRetry: () -> Void
    let onRequest: (PersonMissingTitle) async -> Void

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        content
            // Felt at the card that was tapped, as on the request page: the
            // note can sit above a grid scrolled far down.
            .sensoryFeedback(trigger: model.actionError) { _, message in message == nil ? nil : .error }
            .sensoryFeedback(trigger: model.unconfirmed) { old, new in new.count > old.count ? .warning : nil }
    }

    @ViewBuilder
    private var content: some View {
        if let list = model.list {
            if model.showsEmptyState {
                EmptyStateView(
                    icon: list.tmdbLinked ? "checkmark.circle" : "link",
                    title: AppLanguage.string(list.tmdbLinked ? .personMissingEmpty : .personMissingUnlinked, locale: locale)
                )
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: minimumStateHeight)
            } else if !list.tmdbLinked || list.items.isEmpty {
                // An empty or unlinked list whose refresh failed: the old
                // state may be stale, so offer Retry instead.
                failedState
            } else {
                // Read once per render: it scans the whole list.
                let access = model.requestsAccess
                VStack(alignment: .leading, spacing: noteSpacing) {
                    if model.refreshFailed {
                        refreshFailedNotice
                    } else if access.showsOffNote {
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
            failedState
        } else {
            loading
        }
    }

    private var failedState: some View {
        EmptyStateView(
            icon: "exclamationmark.triangle",
            title: AppLanguage.string(.personMissingError, locale: locale)
        ) {
            retryButton
        }
        .frame(maxWidth: .infinity, minHeight: minimumStateHeight)
    }

    /// Reads the list again; disabled while a read is already out.
    private var retryButton: some View {
        Button(action: onRetry) {
            Label(.commonRetry, systemImage: "arrow.clockwise")
        }
        #if !os(tvOS)
        .buttonStyle(.bordered)
        #endif
        .disabled(model.isLoading)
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

    /// The list on screen could not be read again; Retry reads it again.
    private var refreshFailedNotice: some View {
        HStack(spacing: 12) {
            note(AppLanguage.string(.personMissingError, locale: locale), isError: true)
            retryButton
        }
    }

    private func request(_ title: PersonMissingTitle) {
        Task { await onRequest(title) }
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

    private func openRequestPage(_ title: PersonMissingTitle) {
        Task {
            // The request page reads for the current owner: only open it
            // while that is still the one the list was read for.
            if await model.ownerIsCurrent() { router.openRequestResult(title.result) }
        }
    }

    private func card(_ title: PersonMissingTitle, width: CGFloat, access: PersonMissingRequestsAccess) -> RequestMediaCard {
        RequestMediaCard(
            result: title.result,
            progress: title.cardProgress,
            onTap: model.opensRequestPage(title, access: access) ? { openRequestPage(title) } : nil
        )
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
