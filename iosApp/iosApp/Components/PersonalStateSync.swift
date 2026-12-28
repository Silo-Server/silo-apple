import Foundation
import os

/// The per-item personal state a viewer can change from a card or a detail
/// page. Each maps to one v2 mutation pair. `rating` carries a score, so it
/// goes through `PersonalStateSync.setRating`, not `set`.
enum PersonalStateTarget: String, Sendable {
    case favorite
    case watchlist
    case watched
    case notInterested
    case rating
}

/// A mutation that was sent but never answered. Every v2 favorite, watchlist,
/// watched and rating write is `non_retryable`, so Silo cannot tell whether the
/// server applied it and must not send it again on its own. The change stays
/// held for its owner, item and flag until the viewer discards it.
struct PersonalStateHeldChange: Identifiable, Equatable, Sendable {
    let id: UUID
    let owner: CapturedOrdinaryRequestAuth
    let target: PersonalStateTarget
    let contentId: String
    /// For a rating, whether the unanswered write set one (true) or removed it.
    let included: Bool
}

/// How one dispatched personal-state mutation ended.
enum PersonalStateOutcome: Equatable {
    /// The server answered 204 under the captured owner.
    case applied
    /// Never sent, or the server answered with a non-2xx status. Nothing was
    /// applied; revert and tell the viewer once. The requirement is set when
    /// the server or this app needs an update, so retrying cannot succeed.
    case failed(UpdateRequirement?)
    /// Sent with no answer, or an earlier change to the same flag is still
    /// held. Nothing is re-sent; the viewer can discard the held change.
    case held(PersonalStateHeldChange)
    /// The owner changed, or another change to the same flag is in flight.
    /// Nothing was applied locally and there is nothing to report.
    case skipped
}

enum PersonalStateMutationError: LocalizedError {
    case held(PersonalStateHeldChange)
    /// A change to the same item and flag is already in flight.
    case inFlight

    var errorDescription: String? {
        switch self {
        case .held: return AppLanguage.string(.personalStateHeldMessage)
        case .inFlight: return AppLanguage.string(.errorsApplePersonalStateInFlight)
        }
    }
}

/// Unconfirmed personal-state mutations for the current session, keyed by
/// owner, flag and item. In memory only: a relaunch re-reads the item from
/// the server, which is the authority on what actually landed.
@MainActor
final class PersonalStateHolds {
    static let shared = PersonalStateHolds()

    private var changes: [PersonalStateHeldChange] = []
    private var inFlight: Set<String> = []

    func change(for target: PersonalStateTarget, contentId: String,
                owner: CapturedOrdinaryRequestAuth) -> PersonalStateHeldChange? {
        changes.first {
            $0.target == target && $0.contentId == contentId && $0.owner.sameCredentialIdentity(as: owner)
        }
    }

    func hold(_ change: PersonalStateHeldChange) {
        changes.removeAll {
            $0.target == change.target && $0.contentId == change.contentId
                && $0.owner.sameCredentialIdentity(as: change.owner)
        }
        changes.append(change)
    }

    /// Releases the hold and drops every cache that could still show the
    /// guessed state, so the next read comes from the server.
    func discard(_ change: PersonalStateHeldChange) {
        changes.removeAll { $0.id == change.id }
        PersonalStateSync.invalidateItemState(contentId: change.contentId)
    }

    /// Sign-out and profile or server switches drop every hold.
    func reset() {
        changes.removeAll()
    }

    fileprivate func begin(_ key: String) -> Bool {
        inFlight.insert(key).inserted
    }

    fileprivate func end(_ key: String) {
        inFlight.remove(key)
    }
}

/// The one dispatcher for favorite, watchlist, watched and rating writes. It sends
/// each change once through `APIv2Client` under a captured owner, holds an
/// unanswered change instead of replaying it, and returns only after the
/// owner has been checked again, so callers can apply the result locally.
@MainActor
enum PersonalStateSync {
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "personal-state")

    /// Throws `PersonalStateMutationError.held` for an unanswered or already
    /// held change, `HTTPError.requestIdentityChanged`/`.authorityChanged`
    /// when the owner is no longer current, and the transport or server error
    /// for a definite failure. Returning normally means the server applied it.
    static func set(
        _ target: PersonalStateTarget,
        contentId: String,
        to included: Bool,
        owner suppliedOwner: CapturedOrdinaryRequestAuth? = nil,
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        tokens: TokenStore = .shared,
        holds suppliedHolds: PersonalStateHolds? = nil
    ) async throws {
        try await dispatch(target, contentId: contentId, included: included, owner: suppliedOwner,
                           tokens: tokens, holds: suppliedHolds) { owner in
            switch target {
            case .favorite:
                try await api.setFavoriteMembership(id: contentId, included: included, auth: owner)
            case .watchlist:
                try await api.setWatchlistMembership(id: contentId, included: included, auth: owner)
            case .watched:
                try await api.setWatchedState(id: contentId, included: included, auth: owner)
            case .notInterested:
                try await api.setNotInterested(id: contentId, included: included, auth: owner)
            case .rating:
                preconditionFailure("A rating carries a score; use setRating.")
            }
        }
    }

    /// Sets the viewer's rating of `contentId` to `score` (1 to 10), or
    /// removes it when `score` is nil, with the same owner, hold and
    /// in-flight rules as `set`. One hold covers both directions.
    static func setRating(
        contentId: String,
        to score: Int?,
        owner suppliedOwner: CapturedOrdinaryRequestAuth? = nil,
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        tokens: TokenStore = .shared,
        holds suppliedHolds: PersonalStateHolds? = nil
    ) async throws {
        try await dispatch(.rating, contentId: contentId, included: score != nil, owner: suppliedOwner,
                           tokens: tokens, holds: suppliedHolds) { owner in
            if let score {
                try await api.setRating(id: contentId, score: score, auth: owner)
            } else {
                try await api.deleteRating(id: contentId, auth: owner)
            }
        }
    }

    private static func dispatch(
        _ target: PersonalStateTarget,
        contentId: String,
        included: Bool,
        owner suppliedOwner: CapturedOrdinaryRequestAuth?,
        tokens: TokenStore,
        holds suppliedHolds: PersonalStateHolds?,
        write: (CapturedOrdinaryRequestAuth) async throws -> Void
    ) async throws {
        let holds = suppliedHolds ?? .shared
        let captured: CapturedOrdinaryRequestAuth?
        if let suppliedOwner {
            captured = suppliedOwner
        } else {
            captured = await tokens.captureOrdinaryRequestAuth()
        }
        guard let owner = captured else { throw HTTPError.requestIdentityChanged }
        if let held = holds.change(for: target, contentId: contentId, owner: owner) {
            throw PersonalStateMutationError.held(held)
        }
        let key = "\(target.rawValue)\u{1F}\(contentId)"
        guard holds.begin(key) else { throw PersonalStateMutationError.inFlight }
        defer { holds.end(key) }

        do {
            try await write(owner)
        } catch {
            let delivery = MutationDelivery(error)
            logger.error("""
                \(target.rawValue, privacy: .public) \(included ? "set" : "clear", privacy: .public) \
                \(delivery.rawValue, privacy: .public): \(String(describing: error), privacy: .private)
                """)
            guard delivery == .unconfirmed else { throw error }
            let change = PersonalStateHeldChange(
                id: UUID(), owner: owner, target: target, contentId: contentId, included: included
            )
            holds.hold(change)
            throw PersonalStateMutationError.held(change)
        }
        // The client's fence checked the owner when the response arrived; check
        // again after the hop back here, before any caller writes local state.
        guard await tokens.currentOrdinaryRequestAuth(matchingIdentityOf: owner) != nil else {
            throw HTTPError.authorityChanged
        }
    }

    static func outcome(for error: Error) -> PersonalStateOutcome {
        if let mutation = error as? PersonalStateMutationError {
            switch mutation {
            case .held(let change): return .held(change)
            case .inFlight: return .skipped
            }
        }
        return MutationDelivery(error) == .ownerChanged ? .skipped : .failed(UpdateRequirement(error))
    }

    static func outcome(_ operation: () async throws -> Void) async -> PersonalStateOutcome {
        do {
            try await operation()
            return .applied
        } catch {
            return outcome(for: error)
        }
    }

    /// Drops the cached lists and grids derived from personal flags or watch
    /// progress (Home, Recommendations, Favorites, Watchlist, Not Interested,
    /// library and collection pages), then tells a mounted Home to re-read its
    /// rows. Home stays mounted under a pushed detail page, so without the
    /// notification its Continue Watching and Next Up rows keep the old cards
    /// until the next manual refresh.
    static func invalidateDerivedLists() {
        StartupContentPrefetcher.invalidateDerivedListsInFlight()
        for key in [CacheKey.homeSections, CacheKey.recommendations, CacheKey.favorites, CacheKey.watchlist,
                    CacheKey.notInterested] {
            ResponseCache.shared.remove(key)
        }
        for prefix in ["browse:", "tvlibrary:", "library:", "collection:"] {
            ResponseCache.shared.removeAll(withPrefix: prefix)
        }
        NotificationCenter.default.post(name: .homeSectionsShouldRefresh, object: nil)
    }

    /// Drops every cached read that can show an item's personal flags.
    /// `cardWatched` is set for a watched change made on a card, whose series
    /// page has no refresh of its own under way.
    static func invalidateItemState(contentId: String, seriesId: String? = nil, cardWatched: Bool = false) {
        ResponseCache.shared.removeItemMetadata(contentId: contentId)
        if let seriesId {
            ResponseCache.shared.removeItemMetadata(contentId: seriesId)
        }
        ResponseCache.shared.remove(CacheKey.history)
        invalidateDerivedLists()
        #if os(tvOS)
        ItemDetailCache.shared.markStaleFamily(
            contentId: contentId, cardWatchedSeriesId: cardWatched ? seriesId ?? contentId : nil
        )
        #endif
    }
}
