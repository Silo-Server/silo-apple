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
    private(set) var lastUpdate: MediaRequest?
    /// The most recent follow toggle. Kept apart from `lastUpdate`: no
    /// record of the user's own changed, only their state on the title.
    private(set) var lastTitleState: RequestTitleStateUpdate?
    /// A loaded rail needs every change, even when two titles publish in one render.
    let titleChanges = PassthroughSubject<RequestTitleStateUpdate, Never>()
    /// A season confirmed a toggle without identifying its request. Deliver
    /// each refresh to mounted pages without coalescing different titles.
    let titleRefresh = PassthroughSubject<RequestDetailCache.Key, Never>()
    struct TitleLookup: Hashable {
        private let id = UUID()
        let isMutation: Bool
        let startedAt = ContinuousClock.now
    }

    // Track only lookups in flight. SwiftUI can coalesce two publications
    // for different titles before a waiting page sees the first one.
    @ObservationIgnored private var titleLookups: [TitleLookup: RequestDetailCache.Key] = [:]
    /// The most recent request the user removed. Kept apart from
    /// `lastUpdate`: the record no longer exists, so lists drop it.
    private(set) var lastRemoval: MediaRequest?

    /// A create that is on its way, or whose answer got lost. A card with its
    /// own Request must not offer the title: a second create could act twice.
    private struct CreateHold {
        let key: RequestDetailCache.Key
        var unansweredSince: ContinuousClock.Instant?
    }

    /// One per create, so overlapping creates for a title can't release each
    /// other's.
    private var createHolds: [UUID: CreateHold] = [:]

    func isCreateHeld(_ key: RequestDetailCache.Key) -> Bool {
        createHolds.values.contains { $0.key == key }
    }

    /// The title's page waits for a request sent from a card.
    func isCreateInFlight(_ key: RequestDetailCache.Key) -> Bool {
        createHolds.values.contains { $0.key == key && $0.unansweredSince == nil }
    }

    func holdCreate(_ key: RequestDetailCache.Key) -> UUID {
        let id = UUID()
        createHolds[id] = CreateHold(key: key)
        return id
    }

    func releaseCreate(_ id: UUID) { createHolds[id] = nil }

    /// The hold stays until a read that started later says the title can be
    /// requested. One that says it can't leaves older cards held.
    func createWentUnanswered(_ id: UUID) { createHolds[id]?.unansweredSince = .now }

    func settleCreates(_ requestable: Set<RequestDetailCache.Key>, readStartedAt: ContinuousClock.Instant) {
        createHolds = createHolds.filter { _, hold in
            guard requestable.contains(hold.key), let since = hold.unansweredSince else { return true }
            return readStartedAt < since
        }
    }

    func publish(_ request: MediaRequest) {
        RequestDetailCache.shared.storeOwnRecord(request)
        lastUpdate = request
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

    func publishTitleState(_ update: RequestTitleStateUpdate) {
        let key = RequestDetailCache.Key(mediaType: update.mediaType, tmdbId: update.tmdbId)
        titleLookups = titleLookups.filter { $0.value != key || (update.followingOnly && $0.key.isMutation) }
        RequestDetailCache.shared.applyTitleState(update)
        lastTitleState = update
        titleChanges.send(update)
    }

    /// Sign-out / profile switch: don't leak one account's last mutation
    /// into the next session's `.onChange` observers.
    func reset() {
        titleLookups.removeAll()
        lastUpdate = nil
        lastTitleState = nil
        lastRemoval = nil
        createHolds = [:]
        RequestDetailCache.shared.clear()
    }
}
