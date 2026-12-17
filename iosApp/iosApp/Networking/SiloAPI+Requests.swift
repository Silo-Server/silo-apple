import Foundation

// MARK: - Media requests

/// User-facing endpoints of the server's media-request system
/// (`/api/v2/requests`, TMDB movies + series): search, create, track,
/// cancel, and remove a failed request. Request administration (approve, decline, retry, limits) is
/// web-admin only and has no client here.
extension SiloAPI {
    /// Profile-scoped capability probe. Entry points gate on
    /// `RequestsFeatureStatus.isAvailable`.
    func requestsStatus(expectedIdentity: HTTPRequestIdentity? = nil) async throws -> RequestsFeatureStatus {
        try await apiV2Client.requestsStatus(expectedIdentity: expectedIdentity)
    }

    /// TMDB search annotated with availability + per-user request state.
    func requestsSearch(
        query: String,
        mediaType: RequestMediaType = .all,
        page: Int = 1
    ) async throws -> RequestMediaPage {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.searchRequestMedia(query: query, mediaType: mediaType, page: page)
        }
    }

    /// Curated TMDB carousels (trending/popular/upcoming/on-air).
    func requestsDiscover() async throws -> RequestDiscoverLayout {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.requestDiscoverLayout()
        }
    }

    func requestsDiscoverRow(key: String, page: Int) async throws -> RequestDiscoverySection {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.requestDiscoverRow(key: key, page: page)
        }
    }

    func requestsDetail(mediaType: RequestMediaType, tmdbId: Int) async throws -> RequestMediaDetail {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.requestMediaDetail(mediaType: mediaType, tmdbId: tmdbId)
        }
    }

    func requestOptions(mediaType: RequestMediaType, tmdbId: Int, seasons: [Int] = []) async throws -> RequestOffer {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.requestOptions(mediaType: mediaType, tmdbId: tmdbId, seasons: seasons)
        }
    }

    func pendingRequestOptions(id: String) async throws -> RequestOffer {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.pendingRequestOptions(id: id)
        }
    }

    func updateRequestOptions(id: String, settings: RequestSettings) async throws -> MediaRequest {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.updateRequestOptions(id: id, settings: settings)
        }
    }

    func followRequestSelection(id: String, following: Bool) async throws {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.followRequestSelection(id: id, following: following)
        }
    }

    func createRequest(_ input: CreateRequestInput) async throws -> MediaRequest {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.createRequest(input)
        }
    }

    /// A request offered by a read for `owner`, sent only for that owner.
    func createRequest(_ input: CreateRequestInput, owner: CapturedOrdinaryRequestAuth) async throws -> MediaRequest {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.createRequest(input, owner: owner)
        }
    }

    /// Every request the profile can see, newest first, loaded completely or
    /// not at all.
    func myRequests() async throws -> [MediaRequest] {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.myRequests()
        }
    }

    /// Owner-cancel; the server only allows this while the request hasn't
    /// been submitted to an integration yet.
    func cancelRequest(id: String, reason: String? = nil, selection: Bool = false) async throws -> MediaRequest {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.cancelRequest(id: id, reason: reason, selection: selection)
        }
    }

    /// Owner-remove of a failed request that delivered nothing. Detect it
    /// with `RequestsFeatureStore.removeFailedSupported`.
    func removeFailedRequest(id: String) async throws {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.removeFailedRequest(id: id)
        }
    }

    /// A requests call refused because the capability is off or the account
    /// is blocked means the cached flag may be stale: re-probe so entry
    /// points hide and an open Requests screen closes (see
    /// `RequestsFeatureStore.shouldReprobe(after:)` and `isKnownUnavailable`).
    private func reprobingWhenRequestsAreOff<T>(_ call: () async throws -> T) async throws -> T {
        let owner = ownerSnapshot
        let revision = await RequestsFeatureStore.shared.revision
        do {
            return try await call()
        } catch {
            if RequestsFeatureStore.shouldReprobe(after: error) {
                Task { @MainActor in
                    let store = RequestsFeatureStore.shared
                    guard self === SiloAPI.shared, self.ownerSnapshot == owner,
                          revision == store.revision else { return }
                    store.requireFreshCheck()
                    await store.ensureAccess()
                }
            }
            throw error
        }
    }

    /// Notify the viewer when a title someone else requested lands.
    /// With `owner`, sent only for the owner of the read that offered it.
    func followRequestMedia(
        mediaType: RequestMediaType, tmdbId: Int, catalogSeasonId: String? = nil,
        owner: CapturedOrdinaryRequestAuth? = nil
    ) async throws -> RequestState {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.followRequestMedia(
                mediaType: mediaType, tmdbId: tmdbId, catalogSeasonId: catalogSeasonId, owner: owner
            )
        }
    }

    func unfollowRequestMedia(
        mediaType: RequestMediaType, tmdbId: Int, catalogSeasonId: String? = nil,
        owner: CapturedOrdinaryRequestAuth? = nil
    ) async throws {
        try await reprobingWhenRequestsAreOff {
            try await apiV2Client.unfollowRequestMedia(
                mediaType: mediaType, tmdbId: tmdbId, catalogSeasonId: catalogSeasonId, owner: owner
            )
        }
    }
}
