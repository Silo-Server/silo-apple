import Foundation

/// No grant or report data survives a change of server, account or profile.
@Observable @MainActor
final class IssueStore {
    static let shared = IssueStore()
    private(set) var session: IssueSession?
    private enum Probe { case pending, failed, resolved }
    private var probe = Probe.pending
    var resolved: Bool { probe == .resolved }
    var available: IssueSession? { session?.ready == true ? session : nil }
    @ObservationIgnored private var flight: Task<Bool, Never>?
    @ObservationIgnored fileprivate var revision = 0
    private let client: APIv2Client
    private let owner: () -> HTTPRequestIdentity?

    init(client: APIv2Client = SiloAPI.shared.apiV2Client,
         owner: @escaping @MainActor () -> HTTPRequestIdentity? = { SessionConfiguration.shared.owner }) {
        self.client = client
        self.owner = owner
    }

    func reset(denied: Bool = false) {
        requireFreshCheck()
        session = nil
        if denied { probe = .resolved }
    }

    func requireFreshCheck() {
        revision &+= 1
        flight?.cancel()
        flight = nil
        session?.access = .checking
        probe = .pending
    }

    func refreshIfUnresolved() async {
        guard !resolved, !Task.isCancelled else { return }
        await refresh()
    }

    #if !os(tvOS)
    /// Join launch hydration and give a pending link one retry without
    /// waiting for another foreground transition or refreshing other stores.
    func resolvePendingLink(for identity: HTTPRequestIdentity, retryDelay: Duration = .seconds(1)) async {
        guard owner() == identity else { return }
        if probe == .pending { await refreshIfUnresolved() }
        guard probe == .failed, owner() == identity else { return }
        let stamp = revision
        try? await Task.sleep(for: retryDelay)
        guard stamp == revision, owner() == identity else { return }
        await refreshIfUnresolved()
    }
    #endif

    /// Shell refreshes join. Each new draft supersedes any pending read.
    @discardableResult
    func refresh(for opening: IssueSession? = nil) async -> Bool {
        if let opening {
            guard session === opening else { return false }
        } else if let flight {
            return await flight.value
        }
        guard let identity = owner() else { return false }
        requireFreshCheck()
        let stamp = revision
        let task = Task { @MainActor in
            let captured = await client.tokenStore.captureOrdinaryRequestAuth()
            guard stamp == revision, !Task.isCancelled, owner() == identity else { return false }
            do {
                guard let auth = captured, auth.credentialOwner != .temporary,
                      let profile = auth.profileId else { throw CancellationError() }
                try APIv2Client.requireSettingsIdentity(identity, matches: APIv2Client.requestIdentity(auth, profile: profile))
                if let session, !session.auth.sameCredentialIdentity(as: auth) {
                    self.session = nil
                    if opening != nil { return false }
                }
                let status = try await client.issueStatus(auth: auth)
                guard stamp == revision, !Task.isCancelled, owner() == identity,
                      client.tokenStore.ownerSnapshot.matches(auth) else { return false }
                guard status.available else {
                    reset(denied: true)
                    return false
                }
                if let session {
                    session.status = status
                    session.access = .granted
                } else {
                    session = IssueSession(auth: auth, status: status, store: self, client: client)
                }
                probe = .resolved
                return true
            } catch {
                guard stamp == revision, !Task.isCancelled, owner() == identity else { return false }
                if let captured, !client.tokenStore.ownerSnapshot.matches(captured) { return false }
                if IssueFailure.classify(error, probing: true) == .disabled {
                    reset(denied: true)
                } else {
                    probe = .failed
                    session?.access = .failed
                }
                return false
            }
        }
        flight = task
        let success = await task.value
        if stamp == revision { flight = nil }
        return success
    }
}

@Observable @MainActor
final class IssueSession: Identifiable {
    enum Access { case checking, granted, failed }
    let auth: CapturedOrdinaryRequestAuth
    fileprivate(set) var status: IssueStatus
    fileprivate(set) var access = Access.granted
    private let client: APIv2Client
    private weak var store: IssueStore?

    fileprivate init(auth: CapturedOrdinaryRequestAuth, status: IssueStatus, store: IssueStore, client: APIv2Client) {
        self.auth = auth
        self.status = status
        self.store = store
        self.client = client
    }

    var active: Bool {
        store?.session === self && client.tokenStore.ownerSnapshot.matches(auth)
            && client.tokenStore.temporaryOwnerSnapshot == nil
    }

    var ready: Bool { access == .granted && active }

    func checkAudience() async { _ = await store?.refresh(for: self) }

    // These responses carry no report details or replies that a recheck
    // could have revoked. A lost acknowledgement invites a duplicate write.
    private func isAcknowledgement<T>(_ result: T) -> Bool {
        #if !os(tvOS)
        if let update = result as? IssueUpdate {
            switch update {
            case .commented, .withdrawn: return true
            case .report: return false
            }
        }
        #endif
        return result is IssueConfirmation
    }

    func perform<T>(_ call: (APIv2Client, CapturedOrdinaryRequestAuth) async throws -> T) async throws -> T {
        guard ready, let revision = store?.revision, !Task.isCancelled else { throw CancellationError() }
        do {
            let result = try await call(client, auth)
            guard active, !Task.isCancelled else { throw CancellationError() }
            guard isAcknowledgement(result) || (ready && revision == store?.revision) else {
                throw CancellationError()
            }
            return result
        } catch {
            guard active, revision == store?.revision else { throw CancellationError() }
            guard let failure = IssueFailure.classify(error) else { throw error }
            if failure == .disabled { store?.reset(denied: true) }
            if failure == .forbidden { await checkAudience() }
            throw failure
        }
    }
}
