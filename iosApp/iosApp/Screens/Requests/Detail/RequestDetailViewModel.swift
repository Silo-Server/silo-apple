import Foundation

/// The single primary action on a request detail page, computed fresh from
/// server state on every access so the button can never disagree with the
/// server after a refresh. The view renders exactly ONE button whose
/// label/action vary by case — never two swapped `Button` identities,
/// which would drop tvOS focus mid-morph.
enum RequestPrimaryAction: Equatable {
    case loading
    /// The one-tap request CTA.
    case request
    /// Verify the title again before allowing a request.
    case retry
    /// Submit in flight — same button, relabeled and disabled.
    case submitting
    /// A request exists (or the title is blocked); non-interactive.
    case status(RequestDisplayState)
    /// Already in the library — the button becomes a door to the item.
    case openInLibrary(contentId: String)

    var isInteractive: Bool {
        switch self {
        case .request, .retry, .openInLibrary: true
        case .loading, .submitting, .status: false
        }
    }
}

/// Held by one action at a time. An action that finishes late cannot free a
/// lock a later one holds.
private struct ActionLock {
    private var serial = 0
    private var holder: Int?
    var isHeld: Bool { holder != nil }

    mutating func claim() -> Int {
        serial += 1
        holder = serial
        return serial
    }

    mutating func release(_ claim: Int) {
        if holder == claim { holder = nil }
    }
}

/// A cancel sent without a usable answer.
private struct CancelInDoubt {
    let id = UUID()
    /// Another cancel or a settings change for the request is refused while
    /// this is set.
    var isHeld = true
}

@Observable
@MainActor
final class RequestDetailViewModel {
    let mediaType: RequestMediaType
    let tmdbId: Int
    private var titleKey: RequestDetailCache.Key { .init(mediaType: mediaType, tmdbId: tmdbId) }

    private(set) var detail: RequestMediaDetail?
    /// False while the page shows a cached or provisional first frame; the
    /// view animates the swap to the server's answer.
    private(set) var hasFreshDetail = false
    /// The signed-in user's own record for this title, when there is one:
    /// the stage timestamps, per-quality targets, and the id to cancel.
    private(set) var record: MediaRequest?
    var isCancelling: Bool { cancelLock.isHeld }
    private var cancelLock = ActionLock()
    /// A cancel was sent without a usable answer, and no read of the user's
    /// requests has shown the result yet.
    var isCancelUnconfirmed: Bool { !cancelsInDoubt.isEmpty }
    var isLoading = false
    var error: ErrorState?
    var isSubmitting: Bool { submissionLock.isHeld }
    private var submissionLock = ActionLock()
    /// Inline banner near the CTA for a failed create (already requested,
    /// quota, …) — informational, never a blocking alert.
    private var mutationError: String?
    private var titleRefreshError: String?
    var actionErrorMessage: String? {
        let unconfirmedCancel = isCancelUnconfirmed ? RequestErrorCopy.unconfirmedCancelMessage : nil
        // The notice of a write in doubt says more than the failed read after it.
        if unconfirmedCancel == nil, unconfirmedSubmissionMessage == nil, let titleRefreshError { return titleRefreshError }
        // Another action's error and a write still in doubt must not hide
        // each other.
        let messages = [mutationError, unconfirmedCancel, unconfirmedSubmissionMessage].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    var unconfirmedSubmissionMessage: String? {
        isSubmissionUnconfirmed ? RequestErrorCopy.unconfirmedSubmitMessage : nil
    }
    /// Bumped when the server accepts a new request, for the success haptic.
    private(set) var submittedCount = 0
    /// A follow or unfollow is in flight. The button stays enabled and
    /// focusable (tvOS keeps focus on it); `toggleFollow` ignores presses.
    private(set) var isTogglingFollow = false
    /// The intended state after a lost response. Until a fresh read settles
    /// it, another press retries the read without sending another mutation.
    private var unconfirmedFollow: Bool?
    /// A change elsewhere left the current request in doubt. Check the
    /// title before offering Request or changing notifications.
    private var needsTitleRefresh = false
    private var needsOwnRecordRefresh: Bool
    // A later read can confirm the choice even after the initial retry failed.
    private var followErrorIntent: Bool?
    private var followStartedAt: ContinuousClock.Instant?
    /// Confirms the last follow toggle under the button; cleared by the next
    /// action.
    private(set) var followNotice: String?
    /// Bumped on every accepted follow toggle, for the success haptic.
    private(set) var followToggledCount = 0
    /// Creates and settings saves sent without a usable answer. Both are
    /// `non_retryable`: each holds only its own selection, for a limited time,
    /// and stays listed until the user's own requests settle it.
    private var unconfirmedSubmissions: [UnconfirmedSubmission] = []
    var isSubmissionUnconfirmed: Bool { !unconfirmedSubmissions.isEmpty }
    /// Cancels sent without a usable answer, by request. Cancel is
    /// `non_retryable`: each holds its own request for a limited time, and
    /// stays listed until a read of the user's own requests shows whether it
    /// landed.
    private var cancelsInDoubt: [String: CancelInDoubt] = [:]
    private let submissionHold: Duration
    /// Every request in the last complete `/requests/mine` read this page
    /// made, so a request that turns up later can be told apart.
    private var ownRecordIds: Set<String>?

    private(set) var titleRecords: [MediaRequest] = []
    private(set) var offerRevision = 0
    private(set) var offer: RequestOffer? {
        didSet { offerRevision &+= 1 }
    }
    var usesOffers: Bool { features.offersSupported }
    private(set) var offerFailed = false
    private var needsSeasonScope = false

    var initialDraft: RequestPlanDraft? {
        if needsSeasonScope {
            return RequestPlanDraft(title: .legacy, isSeries: true, requireVersion: requireVersion, requireSeason: true)
        }
        let source = usesOffers ? offer : .legacy
        return source.map { RequestPlanDraft(title: $0, isSeries: canChooseSeasons, requireVersion: requireVersion) }
    }

    var showsOptions = false
    private(set) var staleOptions = false
    private(set) var requireVersion = false

    var canChooseSeasons: Bool { mediaType == .series && features.seasonsSupported }
    /// Playback and requests can coexist when a series has missing seasons.
    var canRequestFromOptions: Bool {
        primaryAction == .request || (canChooseSeasons && detail?.requestableSeasons.isEmpty == false)
            || offer?.availableVersions.isEmpty == false
    }
    var managesSelections: Bool { features.selectionsSupported }
    var canShowOptions: Bool {
        guard hasFreshDetail, ownerIsCurrent else { return false }
        if offerFailed || offer?.selections?.isEmpty == false { return true }
        if canRequestFromOptions && (canChooseSeasons || offer?.options.isEmpty == false || offer?.availableVersions.isEmpty == false) {
            return true
        }
        return titleRecords.contains(where: showsInOptions) && features.offersSupported
    }

    /// Whether the options list this request of the user's. One they withdrew
    /// has nothing left to show; one an admin closed still says so.
    func showsInOptions(_ record: MediaRequest) -> Bool {
        guard record.outcome != .cancelled || record.wasClosed else { return false }
        return canEdit(record) || record.options?.isEmpty == false || record.targets?.isEmpty == false
    }

    private let api: SiloAPI
    private let ownerGeneration: Int
    private var ownerIsCurrent: Bool { ownerGeneration == features.generation && api.ownerSnapshot == owner }
    private let owner: CredentialOwnerSnapshot
    private let cache: RequestDetailCache
    private let features: RequestsFeatureStore
    /// In-flight bus-triggered reload; cancelled and replaced on the next
    /// event so a slow earlier response can't overwrite a newer one.
    private var reloadTask: Task<Void, Never>?
    /// A mutation can start a fresh load while the page is still reading
    /// the previous list. Only the newest load can update the page or cache.
    private var loadGeneration = 0
    /// One load can read the options twice; only the newest read counts.
    private var optionsGeneration = 0
    /// Bumped when a follow toggle settles or another page's toggle arrives.
    /// A detail read that started before the bump may predate the change,
    /// so `load()` reads again instead of installing it.
    private var titleStateRevision = 0

    init(
        mediaType: RequestMediaType,
        tmdbId: Int,
        api: SiloAPI = .shared,
        cache: RequestDetailCache? = nil,
        features: RequestsFeatureStore? = nil,
        submissionHold: Duration = .seconds(60)
    ) {
        self.submissionHold = submissionHold
        self.mediaType = mediaType
        self.tmdbId = tmdbId
        self.api = api
        owner = api.ownerSnapshot
        let cache = cache ?? .shared
        self.cache = cache
        let features = features ?? .shared
        self.features = features
        ownerGeneration = features.generation
        // First frame from what the app already knows — the finished page
        // when this title was read before, the tapped card or record
        // otherwise — and the status from the user's own records. `load()`
        // refreshes all of it in place.
        let key = RequestDetailCache.Key(mediaType: mediaType, tmdbId: tmdbId)
        detail = cache.firstFrameDetail(key)
        record = cache.ownRecord(key)
        needsTitleRefresh = cache.needsRefresh(key)
        needsOwnRecordRefresh = cache.needsOwnRecordRefresh(key)
    }

    var primaryAction: RequestPrimaryAction {
        guard let detail else { return .loading }
        // The same state as the title's card: a title in the library opens
        // it only when no active request says otherwise (missing seasons on
        // their way, a failure).
        let state = RequestDisplayState(availability: detail.availability, request: detail.request)
        // An invalidated request can hide a missing season on a partially
        // available series. Keep Retry reachable until the title read settles.
        if !needsTitleRefresh, managesSelections, detail.availability == .available,
           let id = detail.libraryContentId, !id.isEmpty {
            return .openInLibrary(contentId: id)
        }
        if !needsTitleRefresh, let contentId = state?.libraryItemToOpen(contentId: detail.libraryContentId) {
            return .openInLibrary(contentId: contentId)
        }
        if isSubmitting { return .submitting }
        // Without seasons this button sends the automatic plan itself. With
        // them it opens the options, where only the held choice is blocked.
        if detail.request.requestable, !canChooseSeasons, isHeld(settings: nil, seasons: []) {
            return .status(.unavailable(reason: RequestErrorCopy.unconfirmedToken))
        }
        if needsTitleRefresh && !canFollow { return .retry }
        // A pending title alone cannot tell us which request we may cancel.
        if needsOwnRecordRefresh, !needsTitleRefresh, titleRefreshError != nil, state == .pending { return .retry }
        if let state { return .status(state) }
        // The title annotation drops a request whose download finished but
        // hasn't reached the library, and would offer a duplicate request;
        // the user's own record still knows it's on the way.
        if let recordState = activeRecordState { return .status(recordState) }
        if needsOwnRecordRefresh { return .retry }
        if usesOffers && offer == nil && !offerFailed && !needsSeasonScope { return .loading }
        return .request
    }

    /// The user's own request for this title that ended without landing —
    /// failed or declined — when that's the latest word on it. The page
    /// shows it as the status; the requester's one way forward is to
    /// request again.
    var endedRequest: MediaRequest? {
        guard let own = currentOwnRecord else { return nil }
        if case .needsAttention = RequestDisplayState(record: own) { return own }
        return nil
    }

    /// Stage-track state for a request that exists: the user's record when
    /// they have one (it carries the finer download phase), otherwise the
    /// title annotation. Nil for a title nobody has requested, including one
    /// that can't be requested.
    var progress: RequestProgress? {
        let own = currentOwnRecord
        if let own,
           activeRecordState != nil || endedRequest?.id == own.id || detail?.request.requestId == own.id {
            return RequestProgress(record: own)
        }
        guard let detail,
              let progress = RequestProgress(availability: detail.availability, request: detail.request)
        else { return nil }
        if case .unavailable = progress.display { return nil }
        return progress
    }

    /// The request whose steps and timestamps the page shows.
    var displayedRecord: MediaRequest? { record }

    /// Cancel is offered on the page while the request is still pending.
    var canCancel: Bool {
        guard !managesSelections, let record, !isCancelling, !isCancelHeld(record.id) else { return false }
        return record.canWithdraw(profileId: AuthService.shared.profileId, selectionsSupported: managesSelections)
    }

    /// The user's record while it's still the latest word on the title. A
    /// failed or declined one stops counting once the title is in the
    /// library or another request for it is under way.
    private var currentOwnRecord: MediaRequest? {
        guard let record else { return nil }
        guard record.outcome != .active, let detail else { return record }
        if RequestDisplayState(availability: detail.availability, request: detail.request) == .inLibrary {
            return nil
        }
        if let current = detail.request.requestId, current != record.id { return nil }
        return record
    }

    private var activeRecordState: RequestDisplayState? {
        guard let record, record.outcome == .active else { return nil }
        let state = RequestDisplayState(record: record)
        switch state {
        case .pending, .onTheWay: return state
        default: return nil
        }
    }

    // MARK: Follow

    /// "Notify Me" applies to a title someone else already requested: its
    /// request reads as pending or on the way (the same state the primary
    /// action shows), and the viewer didn't make that request. Independent
    /// of `isFollowing`, so the button stays on screen (and focused on tvOS)
    /// while its label flips.
    var canFollow: Bool {
        guard !managesSelections, features.followSupported, let detail else { return false }
        let request = detail.request
        // `requested_by_viewer` must be present and false: a page built
        // from a card or record without it waits for the server's answer.
        guard request.reason == "already_requested", request.requestedByViewer == false else { return false }
        // Not `record`: `/requests/mine` lists the whole account, so another
        // profile's request would hide the button from a profile the server
        // lets follow. `requested_by_viewer` is per profile.
        switch RequestDisplayState(availability: detail.availability, request: request) {
        case .pending, .onTheWay: return true
        default: return false
        }
    }

    var needsFollowRetry: Bool { needsTitleRefresh || unconfirmedFollow != nil }

    var isFollowing: Bool { detail?.request.following == true }

    static var followedNotice: String { AppLanguage.string(.requestsNoticeFollowing) }
    static var unfollowedNotice: String { AppLanguage.string(.requestsNoticeUnfollowed) }

    /// Recheck a rejected or uncertain toggle before offering another write.
    /// If that read fails, Retry checks the current state again.
    func toggleFollow() async {
        guard ownerIsCurrent, canFollow, let detail, !isTogglingFollow else { return }
        let follow = !isFollowing
        isTogglingFollow = true
        defer { isTogglingFollow = false }
        if needsFollowRetry {
            await load()
            return
        }
        let bus = RequestsEventBus.shared
        let lookup = bus.beginTitleMutation(.init(mediaType: mediaType, tmdbId: tmdbId))
        followStartedAt = lookup.startedAt
        followErrorIntent = nil
        defer { bus.finishTitleLookup(lookup) }
        mutationError = nil
        followNotice = nil
        do {
            let update: RequestTitleStateUpdate
            if follow {
                let state = try await api.followRequestMedia(mediaType: detail.mediaType, tmdbId: detail.tmdbId)
                update = RequestTitleStateUpdate(mediaType: mediaType, tmdbId: tmdbId, request: state,
                                                 startedAt: lookup.startedAt)
            } else {
                try await api.unfollowRequestMedia(mediaType: detail.mediaType, tmdbId: detail.tmdbId)
                update = .unfollowed(mediaType: mediaType, tmdbId: tmdbId, startedAt: lookup.startedAt)
            }
            guard ownerIsCurrent else { return }
            // The bus tracks competing writes even if SwiftUI coalesces
            // them. A recovery read alone cannot supersede this receipt.
            titleStateRevision &+= 1
            if !bus.isTitleLookupCurrent(lookup) {
                unconfirmedFollow = follow
                needsTitleRefresh = true
                // Either write may have committed last. Invalidate the cached
                // action even if this page cannot read the result.
                bus.requestTitleRefresh(.init(mediaType: mediaType, tmdbId: tmdbId))
                await load()
                return
            }
            let current = self.detail?.request ?? detail.request
            self.detail?.request = update.applying(to: current)
            cache.applyTitleState(update)
            confirmFollowToggle(follow, update: update)
        } catch {
            guard ownerIsCurrent else { return }
            titleStateRevision &+= 1
            if RequestMutationFailure.isUncertain(error) {
                // It may have landed. A read under a replaced owner says
                // nothing about this toggle.
                if !RequestMutationFailure.isOwnerChanged(error) {
                    // A second read may confirm the choice while this one
                    // is still fetching the viewer's own records.
                    followErrorIntent = follow
                    unconfirmedFollow = follow
                    await load()
                    guard ownerIsCurrent else { return }
                    if followErrorIntent == nil { return }
                }
                mutationError = RequestErrorCopy.message(for: error)
                return
            }
            mutationError = RequestErrorCopy.message(for: error)
            if Self.isCapabilityProblem(error) {
                // Requests or following went away: let entry points and this
                // button follow the server.
                await features.refresh()
            } else if APIv2MutationOutcome(error, dispatched: false) == .definite {
                // A rejected write cannot supersede a queued change from another
                // page. Recheck even if SwiftUI has not delivered that change yet.
                followErrorIntent = follow
                needsTitleRefresh = true
                await load()
            }
        }
    }

    /// Tells the user, and every card, about a toggle the server accepted.
    private func confirmFollowToggle(_ follow: Bool, update: RequestTitleStateUpdate) {
        RequestsEventBus.shared.publishTitleState(update)
        followNotice = follow ? Self.followedNotice : Self.unfollowedNotice
        followToggledCount += 1
    }

    private static func isCapabilityProblem(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.identifier.hasPrefix("capability_")
    }

    /// The season could not identify its request. A new load supersedes
    /// any detail read started before the confirmation.
    @discardableResult
    func refreshTitle(_ key: RequestDetailCache.Key) -> Task<Void, Never>? {
        guard ownerIsCurrent, key.mediaType == mediaType, key.tmdbId == tmdbId else { return nil }
        // A detail read can omit a download that is still being imported.
        // An empty cache cannot rule it out. Wait for a current /mine answer.
        needsOwnRecordRefresh = true
        record = nil
        followNotice = nil
        // Invalidate older reads now. A foreground read may also start
        // before this task runs, in which case it owns the refresh.
        needsTitleRefresh = true
        loadGeneration &+= 1
        let generation = loadGeneration
        reloadTask?.cancel()
        reloadTask = Task {
            guard generation == loadGeneration else { return }
            await load()
        }
        return reloadTask
    }

    /// Bus consumer: a title's state changed on another page.
    func applyTitleStateUpdate(_ update: RequestTitleStateUpdate) {
        updateRecommendations { $0.applyTitleState(update) }
        guard ownerIsCurrent, update.mediaType == mediaType, update.tmdbId == tmdbId else { return }
        // SwiftUI can deliver an older publication after a toggle times out.
        // It cannot settle that toggle or supersede its recovery read.
        if let followStartedAt, update.startedAt < followStartedAt {
            // Overlapping writes can commit in either order. Only a fresh
            // read can settle them. An older read or queued reply cannot.
            if update.receivedAt >= followStartedAt {
                needsTitleRefresh = true
                titleStateRevision &+= 1
                Task { await load() }
            }
            return
        }
        // Even when the page is still loading or shows another request,
        // a read already in flight can carry the old follow state.
        titleStateRevision &+= 1
        guard let current = detail?.request else { return }
        // A delayed confirmation only settles the request it belongs to.
        if update.followingOnly, update.request?.requestId != current.requestId { return }
        if let following = update.following, current.requestedByViewer != true,
           unconfirmedFollow != nil || following == followErrorIntent {
            // The original recovery read may still be awaiting its response.
            if following == unconfirmedFollow { followToggledCount += 1 }
            followErrorIntent = nil
            // The follow is settled, but only a detail read can confirm
            // which request is current after a separate title refresh.
            unconfirmedFollow = nil
            mutationError = nil
        }
        let updated = update.applying(to: current)
        if updated.following != current.following { followNotice = nil }
        if updated != current { detail?.request = updated }
    }

    /// Recommendations, minus rows the card can't route (unknown types).
    var recommendations: [RequestMediaResult] {
        (detail?.recommendations ?? []).filter { $0.mediaType != .unknown }
    }

    private func updateRecommendations(_ patch: (inout [RequestMediaResult]) -> Void) {
        guard ownerIsCurrent, var cards = detail?.recommendations else { return }
        patch(&cards)
        detail?.recommendations = cards
    }

    /// Bus consumer: no read could show what a title's requests became. This
    /// page's own title reads again on `titleRefresh`.
    func withholdTitleState(_ key: RequestDetailCache.Key) {
        updateRecommendations { $0.withholdTitleState(key) }
    }

    func load() async {
        await load {}
    }

    /// Calls `settled` once the title and its options are in, or can't be. The
    /// user's own list can be many pages long, so nothing waits for it.
    private func load(settled: () -> Void) async {
        let ownList = await loadTitle()
        settled()
        await withTaskCancellationHandler { await ownList?.value } onCancel: { ownList?.cancel() }
    }

    /// Returns the read of the user's own list, still running. Nil when the
    /// load was cancelled or a newer one took over.
    private func loadTitle() async -> Task<Void, Never>? {
        guard ownerIsCurrent else { return nil }
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = detail == nil
        defer { if generation == loadGeneration { isLoading = false } }
        error = nil
        let fresh = await readTitle(generation: generation)
        guard !Task.isCancelled, ownerIsCurrent, generation == loadGeneration else { return nil }
        // Each shows as soon as it arrives: a slow request plugin must not
        // delay the user's own status, nor a slow list the Request button.
        // The list also settles writes in doubt when the title can't be read.
        let ownList = Task { await loadOwnRecords(generation: generation) }
        if let fresh { await loadTitleOptions(for: fresh, generation: generation) }
        return ownList
    }

    /// Reads and shows the title, and tells every card waiting for it how the
    /// read ended. Nil when it failed or its answer no longer counts.
    private func readTitle(generation: Int) async -> RequestMediaDetail? {
        let readStartedAt = ContinuousClock.now
        do {
            let (answer, startedAt) = try await readDetail(generation: generation)
            guard ownerIsCurrent, generation == loadGeneration else { return nil }
            var fresh = answer
            if var cards = fresh.recommendations {
                RequestsEventBus.shared.reconcile(&cards, readStartedAt: startedAt)
                fresh.recommendations = cards
            }
            detail = fresh
            hasFreshDetail = true
            cache.store(fresh)
            // A fresh /mine result can arrive before reopening, while the
            // title refresh still hides it from the first frame.
            if needsTitleRefresh, !needsOwnRecordRefresh, record == nil {
                record = cache.ownRecord(.init(mediaType: mediaType, tmdbId: tmdbId))
            }
            needsTitleRefresh = false
            titleRefreshError = nil
            if let followErrorIntent, fresh.request.following == followErrorIntent {
                self.followErrorIntent = nil
                mutationError = nil
            }
            if let wanted = unconfirmedFollow {
                unconfirmedFollow = nil
                if fresh.request.following == wanted {
                    mutationError = nil
                    // Other screens may already show a different request
                    // or a later status for the one this read confirmed.
                    confirmFollowToggle(wanted, update: RequestTitleStateUpdate(
                        mediaType: mediaType, tmdbId: tmdbId, request: fresh.request, followingOnly: true,
                        startedAt: startedAt))
                }
            }
            RequestsEventBus.shared.settleTitle(titleKey, with: fresh.request, readStartedAt: startedAt)
            return fresh
        } catch {
            // Leaving the page cancels its read, which says nothing about the title.
            guard !Task.isCancelled, ownerIsCurrent, generation == loadGeneration else { return nil }
            if detail == nil {
                self.error = ErrorState(error)
            } else {
                if usesOffers {
                    needsSeasonScope = false
                    offerFailed = true
                    offer = nil
                }
                if (needsTitleRefresh && canFollow) || primaryAction == .retry {
                    titleRefreshError = RequestErrorCopy.message(for: error)
                }
            }
            RequestsEventBus.shared.settleTitle(titleKey, with: nil, readStartedAt: readStartedAt)
            return nil
        }
    }

    private func loadOwnRecords(generation: Int) async {
        let startedAt = ContinuousClock.now
        do {
            let mine = try await api.myRequests()
            guard ownerIsCurrent, generation == loadGeneration else { return }
            guard applyOwnRecords(mine, startedAt: startedAt) else { return }
        } catch {
            // A failed read of the user's records keeps the previous value.
            guard !Task.isCancelled, ownerIsCurrent, generation == loadGeneration else { return }
            if needsOwnRecordRefresh, primaryAction == .retry || primaryAction == .status(.pending) {
                titleRefreshError = RequestErrorCopy.message(for: error)
            }
            return
        }
        // Only the list showed that a write without an answer landed, and
        // the title may have been read before it did. Nothing is left in
        // doubt, so this runs once.
        RequestsEventBus.shared.titleChanged(titleKey)
        guard let fresh = await readTitle(generation: generation) else { return }
        await loadTitleOptions(for: fresh, generation: generation)
    }

    private func loadTitleOptions(for fresh: RequestMediaDetail, generation: Int) async {
        optionsGeneration &+= 1
        let read = optionsGeneration
        let (latest, namedSeasonsOnly, failed) = await readTitleOptions(for: fresh)
        guard !Task.isCancelled, ownerIsCurrent, generation == loadGeneration, read == optionsGeneration else { return }
        needsSeasonScope = namedSeasonsOnly
        offerFailed = failed
        offer = latest
    }

    private func readTitleOptions(
        for fresh: RequestMediaDetail
    ) async -> (offer: RequestOffer?, namedSeasonsOnly: Bool, failed: Bool) {
        guard features.offersSupported, fresh.request.requestable || managesSelections else { return (nil, false, false) }
        do {
            return (try await api.requestOptions(mediaType: mediaType, tmdbId: tmdbId), false, false)
        } catch {
            // Automatic seasons can be complete while a named future season is missing.
            if case APIv2Error.problem(let problem) = error, problem.status == 409,
               canChooseSeasons, fresh.availability == .available, !fresh.requestableSeasons.isEmpty {
                return (nil, true, false)
            }
            return (nil, false, true)
        }
    }

    /// The title's detail, read again when a follow toggle settled while the
    /// read ran: that answer may predate the toggle.
    private func readDetail(generation: Int) async throws -> (RequestMediaDetail, ContinuousClock.Instant) {
        let bus = RequestsEventBus.shared
        let key = RequestDetailCache.Key(mediaType: mediaType, tmdbId: tmdbId)
        while true {
            guard ownerIsCurrent, generation == loadGeneration else { throw CancellationError() }
            let revision = titleStateRevision
            // The bus sees a reversal even if SwiftUI delivers only the next title.
            let lookup = bus.beginTitleLookup(key)
            defer { bus.finishTitleLookup(lookup) }
            let fresh = try await api.requestsDetail(mediaType: mediaType, tmdbId: tmdbId)
            if revision == titleStateRevision, bus.isTitleLookupCurrent(lookup) {
                return (fresh, lookup.startedAt)
            }
            try Task.checkCancellation()
        }
    }

    /// The server's answer to this page's own write, shown until the list that
    /// follows it arrives.
    private func applyOwnAnswer(_ answer: MediaRequest, coversTitle: Bool) {
        titleRecords.removeAll { $0.id == answer.id }
        titleRecords.append(answer)
        titleRecords.sort { $0.createdAt > $1.createdAt }
        if !needsOwnRecordRefresh { record = RequestDetailCache.currentRecord(among: titleRecords) }
        RequestsEventBus.shared.publish(answer, coversTitle: coversTitle)
    }

    /// Returns whether the list showed that a write without an answer landed.
    private func applyOwnRecords(_ mine: [MediaRequest], startedAt: ContinuousClock.Instant) -> Bool {
        cache.storeOwnRecords(mine, startedAt: startedAt)
        let key = RequestDetailCache.Key(mediaType: mediaType, tmdbId: tmdbId)
        guard cache.hasCurrentOwnRecords(for: key) else { return false }
        titleRecords = mine.filter { $0.mediaType == mediaType && $0.tmdbId == tmdbId }
        ownRecordIds = Set(mine.map(\.id))
        let inDoubt = unconfirmedSubmissions.count
        // Older servers leave the profile off the record.
        unconfirmedSubmissions.removeAll { $0.isSettled(by: titleRecords, requiresProfile: managesSelections) }
        needsOwnRecordRefresh = false
        record = cache.ownRecord(key)
        let active = Set(titleRecords.filter { $0.outcome == .active }.map(\.id))
        // The list now shows what each cancel in doubt did.
        let cancelLanded = !active.isSuperset(of: cancelsInDoubt.keys)
        cancelsInDoubt = [:]
        return cancelLanded || unconfirmedSubmissions.count < inDoubt
    }

    func cancel() async {
        guard let record, canCancel else { return }
        let lock = cancelLock.claim()
        defer { cancelLock.release(lock) }
        followErrorIntent = nil
        mutationError = nil
        do {
            let updated = try await api.cancelRequest(id: record.id)
            guard ownerIsCurrent else { return }
            cancelsInDoubt[record.id] = nil
            applyOwnAnswer(updated, coversTitle: false)
            await loadAfterSelectionChange { cancelLock.release(lock) }
        } catch where RequestMutationFailure.isUncertain(error) {
            // Never resend: hold Cancel and let a fresh read show the result.
            // Follow confirmations cannot settle an unrelated cancellation.
            holdCancel(record.id)
            if !RequestMutationFailure.isOwnerChanged(error) {
                await loadAfterSelectionChange { cancelLock.release(lock) }
            }
        } catch {
            mutationError = RequestErrorCopy.message(for: error)
        }
    }

    /// A copy whose cancel is in doubt offers no action until the user's own
    /// list settles it or the hold ends.
    func canCancel(_ selection: RequestSelection) -> Bool {
        selection.canCancel && !isCancelHeld(selection.id)
    }

    private func isCancelHeld(_ id: String) -> Bool { cancelsInDoubt[id]?.isHeld == true }

    private func holdCancel(_ id: String) {
        let cancel = CancelInDoubt()
        cancelsInDoubt[id] = cancel
        Task { [weak self, submissionHold] in
            try? await Task.sleep(for: submissionHold)
            // A later cancel of the same request has its own hold.
            guard let self, cancelsInDoubt[id]?.id == cancel.id else { return }
            cancelsInDoubt[id]?.isHeld = false
        }
    }

    func canEdit(_ request: MediaRequest) -> Bool {
        features.optionsSupported && !isCancelHeld(request.id)
            && request.status == .pending && request.outcome == .active
            && (request.targets ?? []).isEmpty && request.hasRequestingProfile
            && request.requestedByProfileId == AuthService.shared.profileId
    }

    func readOptions(seasons: [Int], editing: String?) async throws -> RequestOffer {
        guard ownerIsCurrent else { throw HTTPError.requestIdentityChanged }
        if let editing { return try await api.pendingRequestOptions(id: editing) }
        return try await api.requestOptions(mediaType: mediaType, tmdbId: tmdbId, seasons: seasons)
    }

    func changeSelection(_ selection: RequestSelection) async {
        guard ownerIsCurrent, managesSelections, !isSubmitting, let current = offer?.selections?.first(where: { $0.id == selection.id }),
              current.requestedByViewer == selection.requestedByViewer,
              current.requestedByViewer ? canCancel(current) : current.following == selection.following else { return }
        let lock = submissionLock.claim()
        defer { submissionLock.release(lock) }
        followErrorIntent = nil
        mutationError = nil
        do {
            if current.requestedByViewer {
                let updated = try await api.cancelRequest(id: current.id, selection: true)
                guard ownerIsCurrent else { return }
                cancelsInDoubt[current.id] = nil
                applyOwnAnswer(updated, coversTitle: false)
            } else {
                try await api.followRequestSelection(id: current.id, following: !current.following)
                followToggledCount += 1
            }
        } catch {
            if current.requestedByViewer, RequestMutationFailure.isUncertain(error) {
                holdCancel(current.id)
            } else {
                mutationError = RequestErrorCopy.message(for: error)
            }
            if RequestMutationFailure.isOwnerChanged(error) { offer = nil; return }
        }
        offer = nil
        await loadAfterSelectionChange { submissionLock.release(lock) }
    }

    /// The changed request says nothing about the title's others, so only a
    /// read made after the change may update the cards.
    private func loadAfterSelectionChange(settled: () -> Void) async {
        RequestsEventBus.shared.titleChanged(titleKey)
        await load(settled: settled)
    }

    /// Whether this exact choice was sent too recently to send again. Other
    /// copies, seasons and requests stay available.
    func isHeld(settings: RequestSettings?, seasons: [Int], editing: String? = nil) -> Bool {
        let submission = submission(settings: settings, seasons: seasons, editing: editing)
        return unconfirmedSubmissions.contains { $0.isHeld && $0.coversSameSelection(as: submission) }
    }

    private func submission(settings: RequestSettings?, seasons: [Int], editing: String?) -> UnconfirmedSubmission {
        UnconfirmedSubmission(
            editing: editing, version: settings?.intent?.selection, seasons: Set(seasons),
            automaticSeasons: hasFreshDetail ? detail?.automaticSeasons : nil,
            choices: Set(settings?.choices ?? []), profileId: AuthService.shared.profileId, knownIds: ownRecordIds)
    }

    private func hold(_ submission: UnconfirmedSubmission) {
        unconfirmedSubmissions.append(submission)
        Task { [weak self, submissionHold] in
            try? await Task.sleep(for: submissionHold)
            guard let self, let index = unconfirmedSubmissions.firstIndex(where: { $0.id == submission.id }) else { return }
            unconfirmedSubmissions[index].isHeld = false
        }
    }

    /// Another request exists for the title, so a new one does not speak for it.
    private var titleHasOtherRequests: Bool {
        managesSelections && (detail?.availability == .available || detail?.request.requestId != nil
            || offer?.selections?.isEmpty == false || titleRecords.contains { $0.outcome == .active })
    }

    /// The main movie action submits validated automatic defaults in one tap.
    func submitRequest() async {
        guard ownerIsCurrent, !isSubmitting, primaryAction == .request else { return }
        if canChooseSeasons || staleOptions {
            showsOptions = true
            return
        }
        if features.offersSupported {
            guard let settings = offer?.settings() else { showsOptions = true; return }
            await submit(settings: settings, seasons: [])
        } else {
            await submit(settings: nil, seasons: [])
        }
    }

    func submit(settings: RequestSettings?, seasons: [Int], editing: String? = nil) async {
        guard ownerIsCurrent, let detail, !isSubmitting,
              !isHeld(settings: settings, seasons: seasons, editing: editing) else { return }
        if let editing {
            guard settings != nil, titleRecords.contains(where: { $0.id == editing && canEdit($0) }) else { return }
        }
        let submission = submission(settings: settings, seasons: seasons, editing: editing)
        // Sending it again is the user's own answer to the earlier notice.
        unconfirmedSubmissions.removeAll { $0.coversSameSelection(as: submission) }
        let coversTitle = editing == nil && !titleHasOtherRequests
        let lock = submissionLock.claim()
        defer { submissionLock.release(lock) }
        followErrorIntent = nil
        mutationError = nil
        do {
            var input = CreateRequestInput(detail: detail)
            if let settings { input.apply(settings, seasons: seasons) }
            let record: MediaRequest
            if let editing, let settings {
                record = try await api.updateRequestOptions(id: editing, settings: settings)
            } else {
                record = try await api.createRequest(input)
            }
            guard ownerIsCurrent else { return }
            ownRecordIds?.insert(record.id)
            applyOwnAnswer(record, coversTitle: coversTitle)
            staleOptions = false
            requireVersion = false
            showsOptions = false
            offer = nil
            submittedCount += 1
            // Re-fetch so `request` reflects authoritative server state
            // (id, status, quota effects) rather than a local guess.
            if coversTitle {
                await load { submissionLock.release(lock) }
            } else {
                await loadAfterSelectionChange { submissionLock.release(lock) }
            }
        } catch where RequestMutationFailure.isUncertain(error) {
            // Never resend: hold this selection and let a fresh read show
            // whether the server took it.
            showsOptions = false
            offer = nil
            hold(submission)
            // Other choices stay available while this one is looked up.
            submissionLock.release(lock)
            // A read under a replaced owner says nothing about this create.
            if !RequestMutationFailure.isOwnerChanged(error) {
                await loadAfterSelectionChange {}
            }
        } catch {
            mutationError = RequestErrorCopy.message(for: error)
            if case APIv2Error.problem(let problem) = error,
               problem.identifier == "validation_failed" || problem.identifier == "conflict",
               features.offersSupported {
                staleOptions = true
                requireVersion = settings?.intent != nil
                offer = nil
                await load {
                    submissionLock.release(lock)
                    showsOptions = true
                }
            }
        }
    }

    /// Bus consumer: another surface mutated this title (e.g. cancel from
    /// My Requests while this page sits in the nav stack).
    func applyRequestUpdate(_ update: RequestRecordUpdate) {
        updateRecommendations { $0.applyRequestUpdate(update) }
        let record = update.record
        guard let detail,
              record.mediaType == detail.mediaType,
              record.tmdbId == detail.tmdbId,
              !isSubmitting, !isCancelling else { return }
        reloadTask?.cancel()
        reloadTask = Task { await load() }
    }
}
