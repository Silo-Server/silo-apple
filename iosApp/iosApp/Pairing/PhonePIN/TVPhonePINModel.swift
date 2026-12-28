#if os(tvOS)
import Foundation

/// What the TV's PIN prompt needs from the server. A request belongs to the
/// account it was started for: once another one is in use, a poll throws
/// `HTTPError.requestIdentityChanged`.
protocol TVPhonePINRequesting: Sendable {
    /// Whether the active server takes PINs from a phone; nil when it
    /// couldn't be asked.
    func isAvailable() async -> Bool?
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
    var client = SiloAPI.shared.apiV2Client
    var phone = PhonePINAPI()

    private struct Capability: Decodable { let state: String }

    func isAvailable() async -> Bool? {
        do {
            let capability: Capability = try await client.http.getUnauthenticatedFromActiveServer(
                "/api/v2/pin-requests/capability", quietStatuses: [404])
            return capability.state == "available"
        } catch HTTPError.http(let status, _) where status < 500 {
            return false
        } catch HTTPError.decodingFailed {
            return false
        } catch {
            return nil
        }
    }

    func start(profileId: String) async throws -> TVPhonePINRequest {
        guard !(await client.tokenStore.hasTemporaryScope()),
              let owner = await client.tokenStore.captureOrdinaryRequestAuth() else { throw HTTPError.requestIdentityChanged }
        let started = try await client.startPINRequest(profileId: profileId, owner: owner)
        return TVPhonePINRequest(started: started, owner: owner)
    }

    func poll(_ request: TVPhonePINRequest) async throws -> PINRequestState {
        try await client.pinRequestState(id: request.started.id, owner: request.owner)
    }

    func cancel(_ request: TVPhonePINRequest) async {
        // The account's newest access token, whichever profile is open by
        // now, or the one it had: the account may be gone from this device.
        let current = await client.tokenStore.captureOrdinaryRequestAuth()
        let auth = current?.account == request.owner.account ? current : request.owner
        guard let bearer = auth?.accessToken else { return }
        await phone.cancel(id: request.started.id, serverURL: request.owner.account.serverURL, bearer: bearer)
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

    /// The server made a request for this prompt: it keeps room for the code,
    /// also while a later request replaces it. Until then the prompt is the
    /// keypad alone.
    private(set) var isOffered = false
    /// The link in the QR code. Secret: never logged or announced.
    private(set) var link: String?

    private let api: any TVPhonePINRequesting
    private let announcer: any PINRequestAnnouncing
    private let timing: Timing
    private var requestID: String?
    private var serverIdentity: String?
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
        var retry = timing.retry
        var isAvailable = await api.isAvailable()
        while isAvailable == nil, !Task.isCancelled {
            await pause(&retry)
            isAvailable = await api.isAvailable()
        }
        guard !Task.isCancelled else { return }
        guard isAvailable == true else { return isOffered = false }
        let identification = Task { await identifyServer() }
        defer { identification.cancel() }
        retry = timing.retry
        while !Task.isCancelled {
            let request: TVPhonePINRequest
            do {
                request = try await start(profileId)
                retry = timing.retry
            } catch {
                guard !Task.isCancelled else { return }
                guard Self.isPassing(error) else { return isOffered = false }
                await pause(&retry)
                continue
            }
            show(request.started)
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
        guard let requestID, let serverIdentity else { return }
        quietTask = Task { [announcer, quiet = timing.quiet] in
            try? await Task.sleep(for: quiet)
            guard !Task.isCancelled else { return }
            announcer.announce(requestID: requestID, serverIdentity: serverIdentity)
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
            try? await Task.sleep(until: min(clock.now + timing.poll(wait), deadline), clock: clock)
            guard !Task.isCancelled else { return .closed }
            do {
                let answer = try await poll(request, until: deadline)
                guard !Task.isCancelled else { return .closed }
                guard let state = answer else { return .ended }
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

    /// Nil at the deadline, however long the server takes: the code is over
    /// then, and what an abandoned poll still answers is dropped.
    private func poll(_ request: TVPhonePINRequest,
                      until deadline: ContinuousClock.Instant) async throws -> PINRequestState? {
        let (answers, answer) = AsyncStream.makeStream(of: Result<PINRequestState?, any Error>.self)
        let poll = Task { [api] in
            do { answer.yield(.success(try await api.poll(request))) } catch { answer.yield(.failure(error)) }
        }
        let expiry = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            answer.yield(.success(nil))
        }
        defer {
            poll.cancel()
            expiry.cancel()
        }
        return try await answers.first { _ in true }?.get()
    }

    private func pause(_ retry: inout Duration) async {
        try? await Task.sleep(for: retry)
        retry = min(retry * 2, timing.retryLimit)
    }

    /// Phones match the TV by the identity: without one it stays quiet, and
    /// asks again.
    private func identifyServer() async {
        serverIdentity = nil
        var retry = timing.retry
        while !Task.isCancelled {
            if let identity = await api.serverIdentity() {
                guard !Task.isCancelled else { return }
                serverIdentity = identity
                return keyPressed()
            }
            await pause(&retry)
        }
    }

    private func show(_ started: PINRequestStarted) {
        isOffered = true
        link = started.verificationUri
        requestID = started.id
        keyPressed()
    }

    private func endAnnouncement() {
        requestID = nil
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
    /// one in trouble, or a session that couldn't be renewed just now. A
    /// refusal, or another account in use, is final.
    private static func isPassing(_ error: any Error) -> Bool {
        if let status = status(of: error) { return status == 401 || status == 408 || status == 429 || status >= 500 }
        switch error {
        case HTTPError.requestIdentityChanged, HTTPError.authorityChanged, APIv2Error.serverUpdateRequired,
             APIv2Error.jellyfinCompatEndpoint, is DecodingError: return false
        default: return true
        }
    }
}
#endif
