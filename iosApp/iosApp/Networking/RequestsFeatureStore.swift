import Foundation

/// The slot is a layout hint. Only a response for this owner can grant access.
@MainActor
@Observable
final class RequestsFeatureStore {
    static let shared = RequestsFeatureStore(api: .shared, persistent: true)

    enum Access: Equatable {
        case checking, granted, denied, failed
    }

    private(set) var access: Access = .checking
    private(set) var showsEntry = false
    private(set) var followSupported = false
    private(set) var optionsSupported = false
    private(set) var versionsSupported = false
    private(set) var selectionsSupported = false
    private(set) var seasonsSupported = false

    var offersSupported: Bool { optionsSupported || versionsSupported || selectionsSupported }

    private(set) var removeFailedSupported = false
    private(set) var missingSeasonsRequestable = false
    var isEnabled: Bool { access == .granted }
    var isResolved: Bool { isEnabled || isKnownUnavailable }
    var isKnownUnavailable: Bool { access == .denied }

    /// The view identity changes only when the owner changes. A refused
    /// operation supersedes reads without rebuilding the page that sent it.
    private(set) var generation = 0
    private(set) var revision = 0
    private(set) var needsCheck = false
    private(set) var checkFailed = false
    var canSend: Bool { isEnabled && !needsCheck }
    @ObservationIgnored private var identity: HTTPRequestIdentity?
    @ObservationIgnored private var flight: Task<Void, Never>?
    @ObservationIgnored private var probesStarted = 0
    @ObservationIgnored private var newestAnswer = 0
    private let probe: @MainActor (HTTPRequestIdentity?) async throws -> RequestsFeatureStatus
    private let persistent: Bool

    init(api: SiloAPI = .shared, persistent: Bool = false) {
        self.persistent = persistent
        probe = { identity in
            try await api.requestsStatus(expectedIdentity: identity)
        }
    }

    init(probe: @escaping @MainActor () async throws -> RequestsFeatureStatus) {
        persistent = false
        self.probe = { _ in try await probe() }
    }

    /// One main actor turn, before the incoming shell chooses its destinations.
    func select(_ owner: HTTPRequestIdentity?, hint: Bool? = nil) {
        guard owner != identity || (owner == nil && showsEntry) else { return }
        resetGrant()
        identity = owner
        showsEntry = owner != nil && hint == true
    }

    /// A reply discarded during removal cannot be used after rollback.
    func recheckAfterRefusedRemoval(_ account: AccountScope) async {
        guard let identity, identity.serverId == account.serverId,
              identity.localAccountId == account.localAccountId, AccountLocalData.permitsWrite(identity) else { return }
        requireFreshCheck()
        await ensureAccess()
    }

    func requireFreshCheck() {
        revision &+= 1
        flight?.cancel()
        flight = nil
        needsCheck = true
        checkFailed = false
        newestAnswer = probesStarted
    }

    private func resetGrant() {
        generation &+= 1
        requireFreshCheck()
        access = .checking
        optionsSupported = false
        versionsSupported = false
        selectionsSupported = false
        seasonsSupported = false
        followSupported = false
        removeFailedSupported = false
        missingSeasonsRequestable = false
    }

    /// Keep the outgoing geometry until the transition commits. No probe
    /// can run on behalf of the departing account during this interval.
    func suspend() {
        resetGrant()
        identity = nil
    }

    func reset() {
        suspend()
        showsEntry = false
    }

    func permits(_ request: HTTPRequestIdentity) -> Bool {
        guard canSend, let identity else { return false }
        return identity.serverId == request.serverId && identity.profileId == request.profileId
            && identity.localAccountId == request.localAccountId && identity.clientFamily == request.clientFamily
            && ServerRegistry.normalize(url: identity.serverURL) == ServerRegistry.normalize(url: request.serverURL)
    }

    /// Lifecycle and view demand join. Explicit invalidations supersede an old check.
    func ensureAccess(force: Bool = false) async {
        guard !persistent || identity != nil else { return }
        if let flight {
            await flight.value
            return
        }
        guard force || needsCheck || !isResolved else { return }
        let stamp = revision
        let task = Task { @MainActor in
            guard !Task.isCancelled, stamp == self.revision else { return }
            await self.refresh()
            if stamp == self.revision { self.flight = nil }
        }
        flight = task
        await task.value
    }

    func refresh() async {
        checkFailed = false
        let owner = identity
        let credentials = TokenStore.shared.ownerSnapshot
        if persistent {
            guard let owner, HTTPRequestIdentity.activeProfile() == owner,
                  SessionConfiguration.shared.owner == owner,
                  TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
        }
        probesStarted &+= 1
        let ordinal = probesStarted
        let gen = generation
        if access == .failed { access = .checking }
        let status = try? await probe(owner)
        guard !Task.isCancelled, gen == generation, ordinal > newestAnswer else { return }
        if persistent {
            guard credentials == TokenStore.shared.ownerSnapshot,
                  TokenStore.shared.temporaryOwnerSnapshot == nil,
                  HTTPRequestIdentity.activeProfile() == owner else { return }
        }
        guard let status else {
            if needsCheck { checkFailed = true }
            if !isResolved { access = .failed }
            return
        }
        if let owner, !AccountLocalData.permitsWrite(owner) { return }
        newestAnswer = ordinal
        needsCheck = false
        checkFailed = false
        optionsSupported = status.isAvailable && status.requestOptionsSupported == true
        versionsSupported = status.isAvailable && status.requestVersionsSupported == true
        selectionsSupported = status.isAvailable && status.requestSelectionsSupported == true
        seasonsSupported = status.isAvailable && status.seasonRequestsSupported == true
        followSupported = status.isAvailable && status.followSupported == true
        removeFailedSupported = status.isAvailable && status.removeFailedSupported == true
        missingSeasonsRequestable = status.isAvailable && status.missingSeasonsRequestable == true
        access = status.isAvailable ? .granted : .denied
        showsEntry = status.isAvailable
        if persistent {
            SessionConfiguration.shared.record { $0.requests = status.isAvailable }
        }
    }

    /// A requests call failed in a way that may mean the cached flag is
    /// stale: the server reports the requests capability off (turned off,
    /// not configured, or unsupported), or refuses the account
    /// (`permission_denied`, which is what an account blocked from requesting
    /// mid-session gets). Callers re-probe on this so entry points hide and
    /// open Requests screens close; the probe's answer, not the failed call,
    /// decides, so a refusal for another reason leaves the flag as it is.
    nonisolated static func shouldReprobe(after error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        switch problem.identifier {
        case "capability_disabled", "capability_not_configured", "capability_unsupported",
             "permission_denied":
            return true
        default:
            return false
        }
    }
}
