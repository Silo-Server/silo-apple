import Foundation
import Synchronization

/// Who a v2 playback session acts for. Every request of the session carries
/// the server's playback installation and runs fenced to the owner captured
/// before the start, so a profile or account switch never starts, reports
/// or stops playback for the replacement owner.
struct PlaybackV2SessionAuthority: Sendable {
    let owner: CapturedOrdinaryRequestAuth
    let installationID: String
    /// `owner` with the newest access token seen, for every copy of this
    /// authority. The token changes while a session plays, and the session's
    /// stop can come after another login took over.
    private let login: Login

    private final class Login: Sendable {
        let newest: Mutex<CapturedOrdinaryRequestAuth>
        init(_ owner: CapturedOrdinaryRequestAuth) { newest = Mutex(owner) }
    }

    init(owner: CapturedOrdinaryRequestAuth, installationID: String) {
        self.owner = owner
        self.installationID = installationID
        login = Login(owner)
    }

    /// A token refresh can supply a new bearer. A different login or profile
    /// may never supply the credentials for an already prepared plan.
    func mediaRequest(
        rawURL: String, sessionId: String, prepared: PreparedPlaybackV3, tokens: TokenStore = .shared
    ) async -> StreamRequest? {
        guard let current = await tokens.currentOrdinaryRequestAuth(matchingIdentityOf: owner),
              !Task.isCancelled else { return nil }
        if prepared.route?.usesGateway == true {
            return StreamRequest.gateway(rawURL: rawURL, serverURL: current.account.serverURL, capturedAuth: current)
        }
        if prepared.isForReceiver {
            return StreamRequest.receiver(rawURL: rawURL, serverURL: current.account.serverURL, capturedAuth: current)
        }
        return StreamRequest.resolve(
            rawURL: rawURL, serverURL: current.account.serverURL,
            additionalHeaders: prepared.plan.stream.headers, accessToken: current.accessToken,
            requiresHeaderAuthenticatedMedia: prepared.serverFeatures.contains(PlaybackProtocolV3.headerAuthenticatedMediaFeature),
            authorizedMediaOriginSessionId: prepared.negotiatedAuthorizedMediaOrigins ? sessionId : nil,
            capturedAuth: current
        )
    }

    /// A start as it went out, with the decision it got.
    struct Start: Sendable {
        /// The request with the transport read when its body was encoded,
        /// and the client features that go with that transport.
        let request: PlaybackV3StartRequest
        let decision: PlaybackV3DecisionResponse
    }

    /// Starts `request`, and resends the identical body once after a
    /// transport failure. The server replays the stored decision for the same
    /// `playback_attempt_id` and body, so an ambiguous first response cannot
    /// allocate a second logical attempt. The plan summaries on their way go
    /// first (``PlanSummaryJournal/waitForSends()``), so the server plans
    /// with the headroom the ending plan reported.
    ///
    /// The media transport is read once, when the body is about to be
    /// encoded, and the resend carries the same one. `transport` is
    /// `.advised` for a start that may take the direct path, and
    /// `.fixed(.regular)` for one that never does (an audiobook, and on an
    /// Automatic device a Watch Party or a start for a receiver).
    func start(_ request: PlaybackV3StartRequest,
               transport: PlaybackTransportChoice,
               advice: @Sendable (CapturedOrdinaryRequestAuth, PlaybackTransportChoice) async -> PlaybackTransportAdvice
                   = { await DirectConnections.shared.transportAdvice(for: $0, choice: $1) },
               api: APIv2Client = SiloAPI.shared.apiV2Client) async throws -> Start {
        try await send(try await prepareStart(request, transport: transport, advice: advice), api: api)
    }

    /// `request` as it goes out, with the transport read now. On a
    /// Direct-only device the read can wait for enrollment and a path, and
    /// cancelling the caller's task ends that wait: nothing is sent then.
    /// A caller that shields the request from cancellation
    /// (``PlaybackCancellationShield``) calls this outside the shield and
    /// ``send(_:api:)`` inside it.
    func prepareStart(
        _ request: PlaybackV3StartRequest,
        transport: PlaybackTransportChoice,
        probe: (@MainActor @Sendable (String) -> Int?)? = nil,
        advice: @Sendable (CapturedOrdinaryRequestAuth, PlaybackTransportChoice) async -> PlaybackTransportAdvice
            = { await DirectConnections.shared.transportAdvice(for: $0, choice: $1) }
    ) async throws -> PlaybackV3StartRequest {
        await PlanSummaryJournal.shared.waitForSends()
        let advice = await advice(owner, transport)
        try Task.checkCancellation()
        guard advice != .stop else { throw DirectOnlyUnavailable() }
        var outgoing = request.applying(advice)
        // The earlier attempt or the wait for a path can outlast a speed test.
        // Read it for each new attempt, but keep the same body for resends.
        if let probe, advice.mediaTransport != .direct {
            let estimate = await probe(owner.account.serverId)
            try Task.checkCancellation()
            outgoing.bandwidthEstimateKbps = estimate
            outgoing.bandwidthEstimateSource = PlaybackV3BufferingQualityRequest.permittedMembers(
                clientFeatures: outgoing.clientFeatures, bandwidthEstimateKbps: estimate,
                bandwidthEstimateSource: PlaybackProtocolV3.BandwidthEstimateSource.probe,
                learnedLimit: outgoing.learnedLimit).bandwidthEstimateSource
        }
        return outgoing
    }

    /// Sends a start prepared by ``prepareStart(_:transport:probe:advice:)``.
    /// `onRetry` runs before a resend that follows a transport failure, after
    /// which a refusal no longer proves that the first request allocated
    /// nothing.
    func send(_ request: PlaybackV3StartRequest,
              api: APIv2Client = SiloAPI.shared.apiV2Client,
              onRetry: () -> Void = {}) async throws -> Start {
        let decision = try await Self.resendingWhenEnrollmentUnreadable(namesTransport: request.mediaTransport != nil) {
            do {
                return try await api.startPlayback(request, installationID: installationID, auth: owner)
            } catch let error as HTTPError {
                guard case .network = error else { throw error }
                onRetry()
                return try await api.startPlayback(request, installationID: installationID, auth: owner)
            }
        }
        return Start(request: request, decision: decision)
    }

    /// How long the server asks a client to wait before it sends such a
    /// request again (its `Retry-After`).
    static let enrollmentRetryDelay: Duration = .seconds(5)

    /// Sends a start or replan, and once more when the server could not read
    /// the device's Direct connections enrollment. It then answers `503
    /// dependency_unavailable` and stores no decision, so the same request
    /// goes again after the wait (`docs/direct-connections-api.md` in
    /// silo-server, "Media Transport"). Only a request that names a transport
    /// goes to a server with that rule.
    static func resendingWhenEnrollmentUnreadable<Response>(
        namesTransport: Bool,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        _ send: () async throws -> Response
    ) async throws -> Response {
        do {
            return try await send()
        } catch APIv2Error.problem(let problem)
            where namesTransport && problem.status == 503 && problem.identifier == "dependency_unavailable" {
            try await sleep(enrollmentRetryDelay)
            return try await send()
        }
    }

    /// Use the media challenge path for a prepared session. If the account
    /// already rotated its token, this reuses it without a second refresh.
    func refreshPreparedMedia(rejectedHeaders: [String: String], http: HTTPClient = SiloAPI.shared.http) async throws {
        _ = try await http.mediaRequestHeaders(expectedAuth: owner, baseHeaders: [:], rejectedHeaders: rejectedHeaders)
    }

    /// Remembers the access token the login uses now. Does nothing once the
    /// login or profile has been replaced.
    func keepNewestLogin(from tokens: TokenStore = .shared) async {
        guard let current = await tokens.currentOrdinaryRequestAuth(matchingIdentityOf: owner) else { return }
        login.newest.withLock { $0 = current }
    }

    func reportProgress(_ sample: PlaybackSequencedSample, for sessionID: String,
                        api: APIv2Client = SiloAPI.shared.apiV2Client) async throws {
        _ = try await api.updatePlaybackProgress(sessionID: sessionID, sample: sample,
            installationID: installationID, auth: owner)
        await keepNewestLogin(from: api.tokenStore)
    }

    /// Stops `sessionID`, carrying the final sample when there is one. One
    /// `stop_id` covers the request and its single resend after a transport
    /// failure; the server records one stop per session and replays it. When
    /// another login or profile takes over before the answer, the stop still
    /// goes out as the owner that started the session.
    ///
    /// Leaving the player cancels the load that may be stopping its session,
    /// so the stop does not run in the caller's task.
    func stop(_ sessionID: String, finalSample: PlaybackSequencedSample?,
              api: APIv2Client = SiloAPI.shared.apiV2Client) async throws {
        try await Task { try await finish(sessionID, finalSample: finalSample, api: api) }.value
    }

    private func finish(_ sessionID: String, finalSample: PlaybackSequencedSample?, api: APIv2Client) async throws {
        let stopID = UUID().uuidString.lowercased()
        func send() async throws {
            _ = try await api.stopPlayback(sessionID: sessionID, stopID: stopID, finalSample: finalSample,
                installationID: installationID, auth: owner)
        }
        await keepNewestLogin(from: api.tokenStore)
        do {
            do {
                try await send()
            } catch HTTPError.network {
                try await send()
            }
        } catch {
            guard await api.wasReplaced(owner, after: error) else { throw error }
            try await api.finishPlayback(sessionID: sessionID, stopID: stopID, finalSample: finalSample,
                installationID: installationID, auth: login.newest.withLock { $0 })
        }
    }

    /// Route events are diagnostics and `non_retryable`: sent once, never
    /// resent, and a 429 simply drops the event.
    func reportRouteEvent(_ event: PlaybackV3RouteEvent,
                          eventID: String = UUID().uuidString.lowercased(),
                          api: APIv2Client = SiloAPI.shared.apiV2Client) async throws {
        try await api.reportPlaybackRouteEvent(event, installationID: installationID, eventID: eventID, auth: owner)
    }
}
