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

@Observable
@MainActor
final class RequestDetailViewModel {
    let mediaType: RequestMediaType
    let tmdbId: Int

    private(set) var detail: RequestMediaDetail?
    /// False while the page shows a cached or provisional first frame; the
    /// view animates the swap to the server's answer.
    private(set) var hasFreshDetail = false
    /// The signed-in user's own record for this title, when there is one:
    /// the stage timestamps, per-quality targets, and the id to cancel.
    private(set) var record: MediaRequest?
    private(set) var isCancelling = false
    /// The answer to this page's own cancel, which already reads again.
    private var ownAnswer: MediaRequest?
    /// A cancel was sent without a usable answer. Cancel is
    /// `non_retryable`, so it stays hidden until a successful read of the
    /// user's requests shows the result.
    var isCancelUnconfirmed: Bool { unconfirmedCancelText != nil }
    var isLoading = false
    var error: ErrorState?
    private(set) var isSubmitting = false
    /// Inline banner near the CTA for a failed create (already requested,
    /// quota, …) — informational, never a blocking alert.
    private var mutationError: String?
    private var titleRefreshError: String?
    var actionErrorMessage: String? { unconfirmedCancelText ?? titleRefreshError ?? mutationError }
    /// The unconfirmed-cancel notice as it was shown, cleared once a read
    /// settles the cancel.
    private var unconfirmedCancelText: String?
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
    /// A create was sent but its outcome is unknown. Create is
    /// `non_retryable`, so the CTA stays held until a fresh detail read
    /// shows whether the request exists.
    private(set) var isSubmissionUnconfirmed = false

    private let api: SiloAPI
    private let owner: CredentialOwnerSnapshot
    private let cache: RequestDetailCache
    private let features: RequestsFeatureStore
    /// In-flight bus-triggered reload; cancelled and replaced on the next
    /// event so a slow earlier response can't overwrite a newer one.
    private var reloadTask: Task<Void, Never>?
    /// A mutation can start a fresh load while the page is still reading
    /// the previous list. Only the newest load can update the page or cache.
    private var loadGeneration = 0
    /// Bumped when a follow toggle settles or another page's toggle arrives.
    /// A detail read that started before the bump may predate the change,
    /// so `load()` reads again instead of installing it.
    private var titleStateRevision = 0

    init(
        mediaType: RequestMediaType,
        tmdbId: Int,
        api: SiloAPI = .shared,
        cache: RequestDetailCache? = nil,
        features: RequestsFeatureStore? = nil
    ) {
        self.mediaType = mediaType
        self.tmdbId = tmdbId
        self.api = api
        owner = api.ownerSnapshot
        let cache = cache ?? .shared
        self.cache = cache
        self.features = features ?? .shared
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
        if !needsTitleRefresh, let contentId = state?.libraryItemToOpen(contentId: detail.libraryContentId) {
            return .openInLibrary(contentId: contentId)
        }
        if isSubmitting { return .submitting }
        if isSubmissionUnconfirmed { return .status(.unavailable(reason: RequestErrorCopy.unconfirmedToken)) }
        // After a cancel, Retry waits until the read that follows has failed.
        if needsTitleRefresh && !canFollow { return isCancelling ? .status(.pending) : .retry }
        // A pending title alone cannot tell us which request we may cancel.
        if needsOwnRecordRefresh, !needsTitleRefresh, titleRefreshError != nil, state == .pending { return .retry }
        if let state { return .status(state) }
        // The title annotation drops a request whose download finished but
        // hasn't reached the library, and would offer a duplicate request;
        // the user's own record still knows it's on the way.
        if let recordState = activeRecordState { return .status(recordState) }
        return needsOwnRecordRefresh ? .retry : .request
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

    /// The user's own request whose steps and timestamps the page shows. Nil
    /// while `progress` describes someone else's.
    var displayedRecord: MediaRequest? { currentOwnRecord }

    /// Cancel is offered on the page while the request is still pending, and
    /// for a new one once the read after it is done.
    var canCancel: Bool {
        guard let record, !isSubmitting, !isCancelling, !isCancelUnconfirmed else { return false }
        return RequestDisplayState(record: record).isCancelable
    }

    /// The user's record while it's still the latest word on the title. It
    /// stops counting once another request for the title is under way, and a
    /// failed or declined one also once the title is in the library.
    private var currentOwnRecord: MediaRequest? {
        guard let record, let detail else { return record }
        // The server leaves the id out when another account made the request.
        if detail.request.status != nil, detail.request.requestId != record.id { return nil }
        if record.outcome != .active,
           RequestDisplayState(availability: detail.availability, request: detail.request) == .inLibrary {
            return nil
        }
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
        guard features.followSupported, let detail else { return false }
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
        guard api.ownerSnapshot == owner, canFollow, let detail, !isTogglingFollow else { return }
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
            guard api.ownerSnapshot == owner else { return }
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
            guard api.ownerSnapshot == owner else { return }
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
                    guard api.ownerSnapshot == owner else { return }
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
        guard api.ownerSnapshot == owner, key.mediaType == mediaType, key.tmdbId == tmdbId else { return nil }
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

    /// Bus consumer: the title was followed or unfollowed on another page.
    func applyTitleStateUpdate(_ update: RequestTitleStateUpdate) {
        guard api.ownerSnapshot == owner, update.mediaType == mediaType, update.tmdbId == tmdbId else { return }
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

    func load() async {
        guard api.ownerSnapshot == owner else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = detail == nil
        defer { if generation == loadGeneration { isLoading = false } }
        error = nil
        do {
            let (fresh, startedAt) = try await readDetail(generation: generation)
            guard api.ownerSnapshot == owner, generation == loadGeneration else { return }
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
            // The user's records follow the title; a failed read keeps the
            // previous value, so a slow list never blocks the page.
            let mineStartedAt = ContinuousClock.now
            do {
                let mine = try await api.myRequests()
                guard api.ownerSnapshot == owner, generation == loadGeneration else { return }
                applyOwnRecords(mine, startedAt: mineStartedAt)
            } catch {
                guard api.ownerSnapshot == owner, generation == loadGeneration else { return }
                // The title shows every request that hasn't finished
                // downloading, so one it doesn't show, or shows as no longer
                // pending, is out of date. Unless it shows someone else's,
                // only the list knows what became of this one.
                if let own = record, own.outcome == .active, own.status != .completed,
                   fresh.request.requestId != own.id || (own.status == .pending && fresh.request.status != .pending) {
                    record = nil
                    if fresh.request.status == nil || fresh.request.requestId == own.id { needsOwnRecordRefresh = true }
                }
                if needsOwnRecordRefresh, primaryAction == .retry || primaryAction == .status(.pending) {
                    titleRefreshError = RequestErrorCopy.message(for: error)
                }
            }
            // The server's answer now decides the CTA; release the hold.
            if isSubmissionUnconfirmed {
                isSubmissionUnconfirmed = false
                mutationError = nil
            }
        } catch {
            guard api.ownerSnapshot == owner, generation == loadGeneration else { return }
            if detail == nil {
                self.error = ErrorState(error)
            } else if (needsTitleRefresh && (canFollow || isCancelling)) || primaryAction == .retry {
                titleRefreshError = RequestErrorCopy.message(for: error)
            }
        }
    }

    /// The title's detail, read again when a follow toggle settled while the
    /// read ran: that answer may predate the toggle.
    private func readDetail(generation: Int) async throws -> (RequestMediaDetail, ContinuousClock.Instant) {
        let bus = RequestsEventBus.shared
        let key = RequestDetailCache.Key(mediaType: mediaType, tmdbId: tmdbId)
        while true {
            guard api.ownerSnapshot == owner, generation == loadGeneration else { throw CancellationError() }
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

    private func applyOwnRecords(_ mine: [MediaRequest], startedAt: ContinuousClock.Instant) {
        cache.storeOwnRecords(mine, startedAt: startedAt)
        let key = RequestDetailCache.Key(mediaType: mediaType, tmdbId: tmdbId)
        guard cache.hasCurrentOwnRecords(for: key) else { return }
        needsOwnRecordRefresh = false
        // The list now shows what the held cancel did.
        unconfirmedCancelText = nil
        record = cache.ownRecord(key)
    }

    func cancel() async {
        guard let record, canCancel else { return }
        isCancelling = true
        followErrorIntent = nil
        mutationError = nil
        do {
            let updated = try await api.cancelRequest(id: record.id)
            // The answer stands when the read below fails. Only a read can say
            // whether the title may be requested again: a cancelled request
            // still counts against the limit.
            ownAnswer = updated
            self.record = nil
            detail?.request = RequestState(from: updated)
            needsTitleRefresh = true
            RequestsEventBus.shared.publish(updated)
            await load()
        } catch where RequestMutationFailure.isUncertain(error) {
            // Never resend: hold Cancel until a fresh read shows the result.
            // Follow confirmations cannot settle an unrelated cancellation.
            unconfirmedCancelText = RequestErrorCopy.unconfirmedCancelMessage
            if !RequestMutationFailure.isOwnerChanged(error) { await load() }
        } catch {
            mutationError = RequestErrorCopy.message(for: error)
        }
        isCancelling = false
    }

    /// One tap, no confirmation dialog — the button is the confirmation.
    func submitRequest() async {
        guard let detail, !isSubmitting, primaryAction == .request else { return }
        isSubmitting = true
        followErrorIntent = nil
        mutationError = nil
        do {
            let created = try await api.createRequest(CreateRequestInput(detail: detail))
            // The answer stands when the read below fails.
            record = created
            RequestsEventBus.shared.publish(created)
            submittedCount += 1
            // Re-fetch so `request` reflects authoritative server state
            // (id, status, quota effects) rather than a local guess.
            await load()
        } catch where RequestMutationFailure.isUncertain(error) {
            // Never resend: hold the CTA and let a fresh read show whether
            // the server created the request.
            isSubmissionUnconfirmed = true
            isSubmitting = false
            // A read under a replaced owner says nothing about this create.
            if !RequestMutationFailure.isOwnerChanged(error) {
                await load()
            }
            if isSubmissionUnconfirmed {
                mutationError = RequestErrorCopy.unconfirmedSubmitMessage
            }
        } catch {
            mutationError = RequestErrorCopy.message(for: error)
        }
        isSubmitting = false
    }

    /// Bus consumer: another surface mutated this title (e.g. cancel from
    /// My Requests while this page sits in the nav stack).
    func applyRequestUpdate(_ record: MediaRequest) {
        guard let detail,
              record.mediaType == detail.mediaType,
              record.tmdbId == detail.tmdbId,
              !isSubmitting, record != ownAnswer else { return }
        reloadTask?.cancel()
        reloadTask = Task { await load() }
    }
}
