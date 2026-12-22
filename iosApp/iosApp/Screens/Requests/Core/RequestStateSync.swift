import Foundation

/// In-place patching of search/discover results after a create, cancel, or
/// follow toggle, so every visible card flips its ribbon immediately without
/// a refetch (the `RequestsEventBus` consumers all funnel through this).
extension RequestState {
    /// The compact card state implied by a full request record. Active
    /// requests block re-requesting; cancelled ones re-open the affordance
    /// (the server's duplicate guard only covers `outcome == active`).
    init(from record: MediaRequest) {
        switch record.outcome {
        case .active, .unknown:
            self.init(
                status: record.status,
                state: record.state,
                requestable: false,
                reason: nil,
                requestId: record.id,
                // The user's own active request: they hear when it lands,
                // and there is nothing for them to follow.
                following: true,
                requestedByViewer: true
            )
        case .cancelled:
            self.init(status: nil, state: nil, requestable: true, reason: nil, requestId: nil)
        case .declined, .failed:
            // Server allows re-requesting after decline/failure (failed rows
            // auto-clear on re-request), but keep the state visible so the
            // card explains itself; detail refetches authoritative state.
            self.init(
                status: record.status,
                state: record.state,
                requestable: true,
                reason: nil,
                requestId: record.id
            )
        }
    }
}

extension Array where Element == RequestMediaResult {
    /// A mutation changes only the matching titles' request state, never
    /// their library availability or artwork.
    ///
    /// One of several requests says nothing about the title, whose own state
    /// follows as a `RequestTitleStateUpdate`.
    mutating func applyRequestUpdate(_ update: RequestRecordUpdate) {
        guard update.coversTitle else { return }
        let record = update.record
        patchRequest(RequestState(from: record), mediaType: record.mediaType, tmdbId: record.tmdbId)
    }

    /// Patch every element for the title whose request state changed
    /// without a record of the user's own (a follow toggle).
    mutating func applyTitleState(_ update: RequestTitleStateUpdate) {
        for index in indices where self[index].mediaType == update.mediaType && self[index].tmdbId == update.tmdbId {
            self[index].request = update.applying(to: self[index].request)
        }
    }

    /// The title's state can no longer be trusted: show none until a read.
    mutating func withholdTitleState(_ key: RequestDetailCache.Key) {
        patchRequest(RequestDetailCache.unknownRequest, mediaType: key.mediaType, tmdbId: key.tmdbId)
    }

    private mutating func patchRequest(_ state: RequestState, mediaType: RequestMediaType, tmdbId: Int) {
        for index in indices where self[index].mediaType == mediaType && self[index].tmdbId == tmdbId {
            self[index].request = state
        }
    }
}

/// A request record of the user's own changed.
struct RequestRecordUpdate: Equatable {
    let record: MediaRequest
    /// False when the title can have other requests, for example a second copy.
    var coversTitle = true
}

/// A title's request state for the viewer changed without a request record
/// of their own changing: they followed or unfollowed someone else's
/// request. Only the server's full response can replace a card's state.
struct RequestTitleStateUpdate: Equatable {
    /// Makes every publication distinct, so `.onChange` observers hear a
    /// toggle that lands on the same state as the previous one.
    private let publicationId = UUID()
    let mediaType: RequestMediaType
    let tmdbId: Int
    /// DELETE returns no request. It clears the follow for the whole title,
    /// even when the receiving page knows a different request for it.
    let request: RequestState?
    var followingOnly = false
    /// A slow reply can arrive after a newer action on another screen.
    var startedAt = ContinuousClock.now
    let receivedAt = ContinuousClock.now

    static func unfollowed(
        mediaType: RequestMediaType, tmdbId: Int, startedAt: ContinuousClock.Instant = .now
    ) -> Self {
        Self(mediaType: mediaType, tmdbId: tmdbId, request: nil, startedAt: startedAt)
    }

    var following: Bool? {
        if let request { return request.following }
        return false
    }

    func applying(to current: RequestState) -> RequestState {
        if let request {
            guard followingOnly else { return request }
            guard current.requestId == request.requestId else { return current }
        }
        guard current.requestedByViewer != true else { return current }
        var updated = current
        updated.following = following
        return updated
    }
}
