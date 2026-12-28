#if os(tvOS)
import Foundation

/// What the TV's PIN prompt needs from the server. A request belongs to the
/// account it was started for: once another one is in use, a poll throws
/// `HTTPError.requestIdentityChanged`.
protocol TVPhonePINRequesting: Sendable {
    /// Whether the active server takes PINs from a phone.
    func isAvailable() async -> Bool
    func start(profileId: String) async throws -> TVPhonePINRequest
    func poll(_ request: TVPhonePINRequest) async throws -> PINRequestState
    /// Best effort; never waited for.
    func cancel(_ request: TVPhonePINRequest) async
    /// The deployment identity phones match the TV by.
    func serverIdentity() async -> String?
}

struct TVPhonePINRequest: Sendable {
    let started: PINRequestStarted
    let owner: CapturedOrdinaryRequestAuth
}

struct LiveTVPhonePINAPI: TVPhonePINRequesting {
    private struct Capability: Decodable { let state: String }

    func isAvailable() async -> Bool {
        let capability: Capability? = try? await HTTPClient.shared.getUnauthenticatedFromActiveServer(
            "/api/v2/pin-requests/capability", quietStatuses: [404])
        return capability?.state == "available"
    }

    func start(profileId: String) async throws -> TVPhonePINRequest {
        guard !(await TokenStore.shared.hasTemporaryScope()),
              let owner = await TokenStore.shared.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        let started = try await SiloAPI.shared.apiV2Client.startPINRequest(profileId: profileId, owner: owner)
        return TVPhonePINRequest(started: started, owner: owner)
    }

    func poll(_ request: TVPhonePINRequest) async throws -> PINRequestState {
        try await SiloAPI.shared.apiV2Client.pinRequestState(id: request.started.id, owner: request.owner)
    }

    func cancel(_ request: TVPhonePINRequest) async {
        // The same session's newest access token, or the one it had: the
        // account may be gone from this device by now.
        let current = await TokenStore.shared.currentOrdinaryRequestAuth(matchingIdentityOf: request.owner)
        guard let bearer = (current ?? request.owner).accessToken else { return }
        await PhonePINAPI().cancel(id: request.started.id, serverURL: request.owner.account.serverURL, bearer: bearer)
    }

    @MainActor
    func serverIdentity() async -> String? {
        guard let server = ServerRegistry.shared.activeServer else { return nil }
        if let saved = ServerIdentity.usable(server.verifiedServerId) { return saved }
        return await ServerIdentityResolver().fetchServerIdentity(serverURL: server.url)
    }
}

/// Tells phones on the network that a request is waiting.
@MainActor
protocol PINRequestAnnouncing: AnyObject {
    func announce(requestID: String, serverIdentity: String)
    func stop()
}

extension TVPairingAdvertiser: PINRequestAnnouncing {}

/// Lets a phone enter the PIN this TV's prompt asks for: keeps one request
/// open while the prompt is, shows its QR code, and hands over the profile
/// token once a phone gave the right PIN. `run` owns everything; cancelling
/// its task withdraws the request.
@MainActor
@Observable
final class TVPhonePINModel {
    struct Timing {
        /// Without a key press this long, the TV announces the request.
        var quiet: Duration = .seconds(3)
        /// Between a request that ended and the next one.
        var restart: Duration = .seconds(3)
        /// Between failed starts, doubled up to `retryLimit`.
        var retry: Duration = .seconds(5)
        var retryLimit: Duration = .seconds(60)
        /// The server's `poll_after`, within reason.
        var poll: (Int) -> Duration = { .seconds(min(max($0, 1), 30)) }
        var lifetime: (Int) -> Duration = { .seconds(max($0, 1)) }
    }

    /// The server takes PINs from a phone: the prompt keeps room for the code.
    private(set) var isOffered = false
    /// The link in the QR code. Secret: never logged or announced.
    private(set) var link: String?

    private let api: any TVPhonePINRequesting
    private let announcer: any PINRequestAnnouncing
    private let timing: Timing
    private var announced: (requestID: String, serverIdentity: String)?
    private var quietTask: Task<Void, Never>?

    init(api: any TVPhonePINRequesting = LiveTVPhonePINAPI(), announcer: (any PINRequestAnnouncing)? = nil,
         timing: Timing = Timing()) {
        self.api = api
        self.announcer = announcer ?? TVPairingAdvertiser()
        self.timing = timing
    }

    /// - Parameter onApproved: takes the profile token and opens the profile,
    ///   or answers false while a PIN typed on the TV is being checked. That
    ///   one wins if it is right; if not, the approval still counts.
    func run(profileId: String, onApproved: @escaping @MainActor (String) -> Bool) async {
        let isAvailable = await api.isAvailable()
        guard !Task.isCancelled else { return }
        isOffered = isAvailable
        guard isAvailable else { return }
        let identity = await api.serverIdentity()
        var retry = timing.retry
        while !Task.isCancelled {
            let request: TVPhonePINRequest
            do {
                request = try await start(profileId)
                retry = timing.retry
            } catch {
                guard !Task.isCancelled else { return }
                guard Self.isPassing(error) else { return isOffered = false }
                try? await Task.sleep(for: retry)
                retry = min(retry * 2, timing.retryLimit)
                continue
            }
            show(request.started, identity: identity)
            let outcome = await follow(request, onApproved: onApproved)
            endAnnouncement()
            if outcome != .gone { withdraw(request) }
            // The code stays up while the profile opens.
            if outcome == .approved { return }
            link = nil
            if outcome == .refused { isOffered = false }
            if outcome != .ended, outcome != .gone { return }
            try? await Task.sleep(for: timing.restart)
        }
    }

    /// A key press on the prompt: the person is using the remote.
    func keyPressed() {
        announcer.stop()
        quietTask?.cancel()
        guard let announced else { return }
        quietTask = Task { [announcer, quiet = timing.quiet] in
            try? await Task.sleep(for: quiet)
            guard !Task.isCancelled else { return }
            announcer.announce(requestID: announced.requestID, serverIdentity: announced.serverIdentity)
        }
    }

    // MARK: -

    private enum Outcome {
        case approved
        /// The server no longer has the request.
        case gone
        /// Over: start another one.
        case ended
        /// The prompt closed.
        case closed
        /// This session can't follow requests, or another account is in use.
        case refused
    }

    /// Finishes even when the prompt closes meanwhile, so that the request
    /// the server made is withdrawn.
    private func start(_ profileId: String) async throws -> TVPhonePINRequest {
        let request = try await Task { [api] in try await api.start(profileId: profileId) }.value
        guard !Task.isCancelled else {
            withdraw(request)
            throw CancellationError()
        }
        return request
    }

    private func follow(_ request: TVPhonePINRequest, onApproved: @MainActor (String) -> Bool) async -> Outcome {
        let clock = ContinuousClock()
        let deadline = clock.now + timing.lifetime(request.started.expiresIn)
        var wait = request.started.pollAfter
        while clock.now < deadline {
            try? await Task.sleep(for: timing.poll(wait))
            guard !Task.isCancelled else { return .closed }
            do {
                let state = try await api.poll(request)
                guard !Task.isCancelled else { return .closed }
                wait = state.pollAfter ?? wait
                switch state.status {
                case "pending": continue
                case "approved":
                    guard let token = state.profileToken, !token.isEmpty else { return .ended }
                    if onApproved(token) { return .approved }
                default: return .ended
                }
            } catch {
                guard !Task.isCancelled else { return .closed }
                if Self.status(of: error) == 404 { return .gone }
                // The network or the server may come back before the code runs out.
                guard Self.isPassing(error) else { return .refused }
            }
        }
        return .ended
    }

    private func show(_ started: PINRequestStarted, identity: String?) {
        link = started.verificationUri
        announced = identity.map { (started.id, $0) }
        keyPressed()
    }

    private func endAnnouncement() {
        announced = nil
        quietTask?.cancel()
        announcer.stop()
    }

    private func withdraw(_ request: TVPhonePINRequest) {
        let background = BackgroundWork(name: "SiloPhonePINCancel")
        Task { [api] in
            await api.cancel(request)
            background.end()
        }
    }

    private static func status(of error: any Error) -> Int? {
        switch error {
        case APIv2Error.problem(let problem): problem.status
        case APIv2Error.httpStatus(let status): status
        default: nil
        }
    }

    /// Whether the same call may succeed later: no answer, a busy server or
    /// one in trouble. A refusal, or another account in use, is final.
    private static func isPassing(_ error: any Error) -> Bool {
        if let status = status(of: error) { return status == 408 || status == 429 || status >= 500 }
        switch error {
        case HTTPError.requestIdentityChanged, HTTPError.authorityChanged, APIv2Error.serverUpdateRequired,
             APIv2Error.jellyfinCompatEndpoint, is DecodingError: return false
        default: return true
        }
    }
}
#endif
