import Combine
import Foundation

/// Broadcast of the most recent request mutation (create/cancel result, or
/// a removed request) so
/// every mounted requests surface can patch its own items in place instead
/// of refetching. A broadcast value, not a queue — a screen that mounts
/// after the event fired does its normal fetch and already sees current
/// state.
@MainActor
@Observable
final class RequestsEventBus {
    static let shared = RequestsEventBus()

    // A rail needs every record change, including two titles updated
    // before SwiftUI renders the next frame.
    let recordChanges = PassthroughSubject<(record: MediaRequest, removed: Bool), Never>()
    private(set) var lastUpdate: RequestRecordUpdate?
    /// The most recent follow toggle. Kept apart from `lastUpdate`: no
    /// record of the user's own changed, only their state on the title.
    private(set) var lastTitleState: RequestTitleStateUpdate?
    /// A loaded rail needs every change, even when two titles publish in one render.
    let titleChanges = PassthroughSubject<RequestTitleStateUpdate, Never>()
    /// A season confirmed a toggle without identifying its request. Deliver
    /// each refresh to mounted pages without coalescing different titles.
    let titleRefresh = PassthroughSubject<RequestDetailCache.Key, Never>()
    /// One of a title's requests changed and no read could show the result.
    /// Mounted cards drop the state they show.
    let titleStateWithheld = PassthroughSubject<RequestDetailCache.Key, Never>()
    struct TitleLookup: Hashable {
        private let id = UUID()
        let isMutation: Bool
        let startedAt = ContinuousClock.now
    }

    // Track only lookups in flight. SwiftUI can coalesce two publications
    // for different titles before a waiting page sees the first one.
    @ObservationIgnored private var titleLookups: [TitleLookup: RequestDetailCache.Key] = [:]
    private struct TitleChange {
        let at = ContinuousClock.now
        var isWithheld = false
    }

    /// Titles whose requests changed, until a read made after the change
    /// answers. A failed one withholds the state once.
    @ObservationIgnored private var unsettledTitles: [RequestDetailCache.Key: TitleChange] = [:]
    /// What each title's cards were told last. A list whose read began before
    /// `at` does not show it yet.
    private struct CardChange {
        let at: ContinuousClock.Instant
        let apply: (inout [RequestMediaResult]) -> Void
    }

    @ObservationIgnored private var cardChanges: [RequestDetailCache.Key: [CardChange]] = [:]
    /// The most recent request the user removed. Kept apart from
    /// `lastUpdate`: the record no longer exists, so lists drop it.
    private(set) var lastRemoval: MediaRequest?

    /// Pass `coversTitle: false` when only one of a title's requests changed.
    func publish(_ request: MediaRequest, coversTitle: Bool = true) {
        RequestDetailCache.shared.storeOwnRecord(request, coversTitle: coversTitle)
        let update = RequestRecordUpdate(record: request, coversTitle: coversTitle)
        if coversTitle {
            cardChanges[.init(mediaType: request.mediaType, tmdbId: request.tmdbId)] =
                [CardChange(at: .now) { $0.applyRequestUpdate(update) }]
        }
        lastUpdate = update
        recordChanges.send((request, false))
    }

    /// Lists drop the row, and the record no longer seeds the title's page.
    /// The title's own request state is left to the next read: another
    /// request for it may exist, so a removal says nothing about it.
    func publishRemoval(_ request: MediaRequest) {
        RequestDetailCache.shared.forgetOwnRecord(request)
        lastRemoval = request
        recordChanges.send((request, true))
    }

    func beginTitleLookup(_ key: RequestDetailCache.Key) -> TitleLookup {
        let token = TitleLookup(isMutation: false)
        titleLookups[token] = key
        return token
    }

    /// A recovery GET can supersede other reads, but a write that finishes
    /// after the GET still needs to publish its receipt.
    func beginTitleMutation(_ key: RequestDetailCache.Key) -> TitleLookup {
        let token = TitleLookup(isMutation: true)
        titleLookups[token] = key
        return token
    }

    /// False if a newer toggle or a profile change superseded the lookup.
    func isTitleLookupCurrent(_ token: TitleLookup) -> Bool {
        titleLookups[token] != nil
    }

    func finishTitleLookup(_ token: TitleLookup) {
        titleLookups[token] = nil
    }

    func requestTitleRefresh(_ key: RequestDetailCache.Key) {
        titleLookups = titleLookups.filter { $0.value != key }
        RequestDetailCache.shared.invalidateRequestState(key)
        titleRefresh.send(key)
    }

    /// One of the title's requests changed, or may have. Its record cannot
    /// speak for the title, so cards wait for the next read.
    func titleChanged(_ key: RequestDetailCache.Key) {
        unsettledTitles[key] = TitleChange()
    }

    /// Tells every card how a detail read ended, `request` being nil when it
    /// failed. Ignored unless the title still waits for a read this recent.
    func settleTitle(_ key: RequestDetailCache.Key, with request: RequestState?, readStartedAt: ContinuousClock.Instant) {
        guard let change = unsettledTitles[key], readStartedAt >= change.at else { return }
        if let request {
            publishTitleState(RequestTitleStateUpdate(
                mediaType: key.mediaType, tmdbId: key.tmdbId, request: request, startedAt: readStartedAt), fromRead: true)
        } else if !change.isWithheld {
            unsettledTitles[key]?.isWithheld = true
            withholdTitleState(key, changedAt: change.at, readStartedAt: readStartedAt)
        }
    }

    /// A failed read after a change leaves the title's state unknown. Lookups
    /// that started after it can still answer.
    private func withholdTitleState(
        _ key: RequestDetailCache.Key, changedAt: ContinuousClock.Instant, readStartedAt: ContinuousClock.Instant
    ) {
        cardChanges[key] = [CardChange(at: changedAt) { $0.withholdTitleState(key) }]
        titleLookups = titleLookups.filter { $0.value != key || $0.key.startedAt > readStartedAt }
        // Observers that have not seen this state yet must not restore it.
        if let last = lastTitleState, last.mediaType == key.mediaType, last.tmdbId == key.tmdbId { lastTitleState = nil }
        RequestDetailCache.shared.invalidateRequestState(key)
        titleStateWithheld.send(key)
        titleRefresh.send(key)
    }

    /// `fromRead` marks the answer of a detail read, which says nothing about
    /// lookups that started after it. A write's receipt supersedes them all.
    func publishTitleState(_ update: RequestTitleStateUpdate, fromRead: Bool = false) {
        let key = RequestDetailCache.Key(mediaType: update.mediaType, tmdbId: update.tmdbId)
        titleLookups = titleLookups.filter {
            $0.value != key || (update.followingOnly && $0.key.isMutation)
                || (fromRead && $0.key.startedAt > update.startedAt)
        }
        if let change = unsettledTitles[key], update.startedAt >= change.at, update.request != nil, !update.followingOnly {
            unsettledTitles[key] = nil
        }
        let change = CardChange(at: fromRead ? update.startedAt : update.receivedAt) { $0.applyTitleState(update) }
        if update.request != nil, !update.followingOnly {
            cardChanges[key] = [change]
        } else {
            cardChanges[key, default: []].append(change)
        }
        RequestDetailCache.shared.applyTitleState(update)
        lastTitleState = update
        titleChanges.send(update)
    }

    /// Brings a list up to date with what its titles' cards were told after
    /// its read began. Every list of cards passes here before it shows.
    func reconcile(_ cards: inout [RequestMediaResult], readStartedAt: ContinuousClock.Instant) {
        for key in Set(cards.map { RequestDetailCache.Key(mediaType: $0.mediaType, tmdbId: $0.tmdbId) }) {
            for change in cardChanges[key] ?? [] where change.at > readStartedAt { change.apply(&cards) }
        }
    }

    /// Reads a title's state after one of its requests changed and tells every
    /// card. A failed read withholds the state. Nothing is sent or
    /// published once another owner acts.
    func refreshTitleState(_ key: RequestDetailCache.Key, api: SiloAPI, owner: CredentialOwnerSnapshot) async {
        guard api.ownerSnapshot == owner else { return }
        titleChanged(key)
        let lookup = beginTitleLookup(key)
        defer { finishTitleLookup(lookup) }
        let fresh = try? await api.requestsDetail(mediaType: key.mediaType, tmdbId: key.tmdbId)
        guard !Task.isCancelled, api.ownerSnapshot == owner, isTitleLookupCurrent(lookup) else { return }
        settleTitle(key, with: fresh?.request, readStartedAt: lookup.startedAt)
    }

    /// Sign-out / profile switch: don't leak one account's last mutation
    /// into the next session's `.onChange` observers.
    func reset() {
        titleLookups.removeAll()
        unsettledTitles.removeAll()
        cardChanges.removeAll()
        lastUpdate = nil
        lastTitleState = nil
        lastRemoval = nil
        RequestDetailCache.shared.clear()
    }
}
