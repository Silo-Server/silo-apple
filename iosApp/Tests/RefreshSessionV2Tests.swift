import Foundation
import XCTest
@testable import Silo

/// Token refresh runs on `POST /api/v2/auth/refresh` for both the ordinary
/// and the captured-identity (scoped) request paths. Only a rejected
/// credential ends the session; an update-required answer keeps it and
/// surfaces the update instead of the request's 401.
final class RefreshSessionV2Tests: XCTestCase {
    private static let serverId = "server"
    private static let serverURL = "https://refresh.example"
    private static let resourcePath = "/api/v2/account/me"
    private static let rotatedTokens = #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600}"#
    private static let upgradeProblem = """
    {"type":"https://siloserver.org/docs/api/v2/problems/client_upgrade_required",
     "title":"Client upgrade required","status":410,"detail":"This client version is no longer supported."}
    """

    private enum Flow: CaseIterable {
        case ordinary
        case scoped
    }

    private struct Harness {
        let tokens: TokenStore
        let http: HTTPClient
        let stub: StubURLProtocol.Handler
        let identity: HTTPRequestIdentity

        func send(_ flow: Flow) async throws -> HTTPRawResponse {
            switch flow {
            case .ordinary:
                try await http.requestData(method: "GET", path: RefreshSessionV2Tests.resourcePath)
            case .scoped:
                try await http.requestData(
                    method: "GET",
                    path: RefreshSessionV2Tests.resourcePath,
                    requestIdentity: identity
                )
            }
        }
    }

    /// The resource answers `rejection` (a bare 401 by default) until it sees
    /// the rotated bearer; the refresh route answers `refresh`.
    private func harness(
        refresh: StubURLProtocol.Response,
        rejection: StubURLProtocol.Response = .status(401)
    ) async throws -> Harness {
        try await harness(
            accessToken: "access",
            refreshReply: { _ in refresh },
            resourceReply: { request in
                request.header("Authorization") == "Bearer new-access" ? .json("{}") : rejection
            }
        )
    }

    private func observeSessionExpiry() -> (count: ExpiryCounter, token: NSObjectProtocol) {
        let count = ExpiryCounter()
        let token = NotificationCenter.default.addObserver(forName: .siloSessionExpired, object: nil,
            queue: nil) { _ in count.increment() }
        return (count, token)
    }

    // MARK: Success

    func testUnauthorizedRequestRefreshesThroughV2AndRetries() async throws {
        for flow in Flow.allCases {
            let h = try await harness(refresh: .json(Self.rotatedTokens))

            let response = try await h.send(flow)

            XCTAssertEqual(response.statusCode, 200, "\(flow)")
            XCTAssertEqual(h.stub.requests.map(\.path),
                [Self.resourcePath, "/api/v2/auth/refresh", Self.resourcePath], "\(flow)")
            let refresh = h.stub.requests[1]
            XCTAssertEqual(refresh.method, "POST")
            XCTAssertNil(refresh.header("Authorization"), "refreshSession is public")
            XCTAssertNil(refresh.header("X-Profile-Id"), "refreshSession is public")
            let body = try XCTUnwrap(refresh.body)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String],
                ["refresh_token": "refresh"], "\(flow)")
            let access = await h.tokens.getAccessToken()
            let rotated = await h.tokens.getRefreshToken()
            XCTAssertEqual(access, "new-access", "\(flow)")
            XCTAssertEqual(rotated, "new-refresh", "\(flow)")
        }
    }

    /// A role change answers requests that carry an access token minted
    /// before it with 401 `token_refresh_required`. The refresh token still
    /// works: the request refreshes quietly, retries once with the new bearer,
    /// and the session never ends.
    func testTokenRefreshRequiredRefreshesAndRetriesWithoutEndingTheSession() async throws {
        let (expiry, observer) = observeSessionExpiry()
        defer { NotificationCenter.default.removeObserver(observer) }
        let problem = """
        {"type":"https://siloserver.org/docs/api/v2/problems/token_refresh_required",
         "title":"Token refresh required","status":401,"detail":"Refresh the access token."}
        """
        for flow in Flow.allCases {
            let h = try await harness(refresh: .json(Self.rotatedTokens),
                rejection: .json(problem, status: 401, headers: ["Content-Type": "application/problem+json"]))

            let response = try await h.send(flow)

            XCTAssertEqual(response.statusCode, 200, "\(flow)")
            XCTAssertEqual(h.stub.requests.map(\.path),
                [Self.resourcePath, "/api/v2/auth/refresh", Self.resourcePath], "\(flow)")
            XCTAssertEqual(h.stub.requests.last?.header("Authorization"), "Bearer new-access", "\(flow)")
            let access = await h.tokens.getAccessToken()
            let refresh = await h.tokens.getRefreshToken()
            XCTAssertEqual(access, "new-access", "\(flow)")
            XCTAssertEqual(refresh, "new-refresh", "\(flow)")
        }
        XCTAssertEqual(expiry.value, 0)
    }

    // MARK: Failure classification

    /// 400, 401 and 403 reject the credential and end the session. Everything
    /// else keeps it: 422 (a body the contract refused; the client never
    /// sends a blank token), a 410 that is not an upgrade answer, and
    /// retryable statuses. The request keeps its original 401 either way.
    func testRefreshRejectionEndsTheSessionOnlyForCredentialStatuses() async throws {
        let (expiry, observer) = observeSessionExpiry()
        defer { NotificationCenter.default.removeObserver(observer) }
        let cases: [(Int, String, Bool)] = [
            (400, "malformed_request", true),
            (401, "session_expired", true),
            (401, "invalid_token", true),
            (403, "forbidden", true),
            (422, "validation_failed", false),
            (410, "playback_session_ended", false),
            (429, "rate_limited", false),
            (503, "service_unavailable", false),
        ]
        for flow in Flow.allCases {
            for (status, type, terminal) in cases {
                let name = "\(flow) \(status) \(type)"
                let problem = #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"t","status":\#(status)}"#
                let h = try await harness(refresh: .json(problem, status: status,
                    headers: ["Content-Type": "application/problem+json"]))
                let expiredBefore = expiry.value

                do {
                    _ = try await h.send(flow)
                    XCTFail("expected the original 401: \(name)")
                } catch {
                    XCTAssertEqual((error as? HTTPError)?.statusCode, 401, name)
                }

                XCTAssertEqual(h.stub.requests.map(\.path), [Self.resourcePath, "/api/v2/auth/refresh"], name)
                let access = await h.tokens.getAccessToken()
                let refresh = await h.tokens.getRefreshToken()
                if terminal {
                    XCTAssertNil(access, name)
                    XCTAssertNil(refresh, name)
                    XCTAssertEqual(expiry.value, expiredBefore + 1, name)
                } else {
                    XCTAssertEqual(access, "access", name)
                    XCTAssertEqual(refresh, "refresh", name)
                    XCTAssertEqual(expiry.value, expiredBefore, name)
                }
            }
        }
    }

    // MARK: Update required

    func testUpgradeAnswerKeepsTheSessionAndSurfacesTheUpdate() async throws {
        let (expiry, observer) = observeSessionExpiry()
        defer { NotificationCenter.default.removeObserver(observer) }
        let replies: [(String, StubURLProtocol.Response)] = [
            ("problem document", .json(Self.upgradeProblem, status: 410,
                headers: ["Content-Type": "application/problem+json"])),
            ("v1 envelope", .json(#"{"error":"client_upgrade_required","message":"Upgrade required"}"#, status: 410)),
        ]
        for flow in Flow.allCases {
            for (shape, reply) in replies {
                let name = "\(flow) \(shape)"
                let h = try await harness(refresh: reply)

                do {
                    _ = try await h.send(flow)
                    XCTFail("expected the update to surface: \(name)")
                } catch {
                    XCTAssertEqual(UpdateRequirement(error), .app, name)
                    XCTAssertEqual(error.localizedDescription, UpdateRequirement.appMessage, name)
                }

                XCTAssertEqual(h.stub.requests.map(\.path), [Self.resourcePath, "/api/v2/auth/refresh"], name)
                let access = await h.tokens.getAccessToken()
                let refresh = await h.tokens.getRefreshToken()
                XCTAssertEqual(access, "access", name)
                XCTAssertEqual(refresh, "refresh", name)
            }
        }
        XCTAssertEqual(expiry.value, 0)
    }

    /// A v1-only server answers the v2 refresh route with Go's plain 404. That
    /// proves the server needs an update: the verdict is recorded for the
    /// active server and the saved session stays.
    @MainActor
    func testLegacyNotFoundRecordsServerUpdateAndKeepsTheSession() async throws {
        let monitor = ConnectionMonitor.shared
        let previousProvider = monitor.activeServerIdProvider
        monitor.activeServerIdProvider = { Self.serverId }
        monitor.resetContractStatus()
        defer {
            monitor.resetContractStatus()
            monitor.activeServerIdProvider = previousProvider
        }
        let (expiry, observer) = observeSessionExpiry()
        defer { NotificationCenter.default.removeObserver(observer) }

        for flow in Flow.allCases {
            monitor.resetContractStatus()
            let h = try await harness(refresh: .text("404 page not found\n", status: 404))

            do {
                _ = try await h.send(flow)
                XCTFail("expected the update to surface: \(flow)")
            } catch {
                XCTAssertEqual(UpdateRequirement(error), .server, "\(flow)")
                XCTAssertEqual(ErrorState(error).message, UpdateRequirement.serverMessage, "\(flow)")
            }

            XCTAssertTrue(monitor.isServerUpdateRequired, "\(flow)")
            let access = await h.tokens.getAccessToken()
            let refresh = await h.tokens.getRefreshToken()
            XCTAssertEqual(access, "access", "\(flow)")
            XCTAssertEqual(refresh, "refresh", "\(flow)")
        }
        XCTAssertEqual(expiry.value, 0)
    }

    /// Another service's 404 on the refresh route is not update evidence.
    @MainActor
    func testOtherNotFoundIsNotUpdateEvidence() async throws {
        let monitor = ConnectionMonitor.shared
        let previousProvider = monitor.activeServerIdProvider
        monitor.activeServerIdProvider = { Self.serverId }
        monitor.resetContractStatus()
        defer {
            monitor.resetContractStatus()
            monitor.activeServerIdProvider = previousProvider
        }
        let h = try await harness(refresh: .text("<h1>404 page not found</h1>", status: 404, contentType: "text/html"))

        do {
            _ = try await h.send(.ordinary)
            XCTFail("expected the original 401")
        } catch {
            XCTAssertEqual((error as? HTTPError)?.statusCode, 401)
            XCTAssertNil(UpdateRequirement(error))
        }
        XCTAssertFalse(monitor.isServerUpdateRequired)
        let access = await h.tokens.getAccessToken()
        XCTAssertEqual(access, "access")
    }

    // MARK: Unreachable refresh

    /// A JWT-shaped token whose `exp` is `expiresIn` seconds from now.
    private static func jwt(_ label: String, expiresIn: TimeInterval) -> String {
        let exp = Date().timeIntervalSince1970 + expiresIn
        let payload = try! JSONSerialization.data(withJSONObject: ["exp": exp, "iat": exp - 3600, "sub": label])
        let encoded = payload.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "h.\(encoded).s"
    }

    private func harness(
        accessToken: String,
        refreshReply: @escaping StubURLProtocol.Reply,
        resourceReply: @escaping StubURLProtocol.Reply = { _ in .json("{}") },
        refreshFlightJoinObserver: (@Sendable (RefreshFlightJoinKind) -> Void)? = nil
    ) async throws -> Harness {
        let name = "RefreshSessionV2Tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        addTeardownBlock {
            _ = await tokens.clearTokens()
            UserDefaults().removePersistentDomain(forName: name)
            await MainActor.run { ConnectionMonitor.shared.noteServerResponded() }
        }
        await tokens.switchActiveServer(serverId: Self.serverId)
        await tokens.setServerUrl(Self.serverURL)
        await tokens.setProfileId("profile")
        let saved = await tokens.saveTokens(accessToken: accessToken, refreshToken: "refresh")
        XCTAssertTrue(saved)

        let stub = StubURLProtocol.Handler()
        stub.route(StubURLProtocol.method("POST", path: HTTPClient.refreshPath), refreshReply)
        stub.route(StubURLProtocol.path(Self.resourcePath), resourceReply)
        let identity = HTTPRequestIdentity(serverId: Self.serverId, serverURL: Self.serverURL,
            profileId: "profile", clientFamily: "mobile")
        let http = HTTPClient(
            session: stub.makeSession(),
            tokenStore: tokens,
            refreshFlightJoinObserver: refreshFlightJoinObserver
        )
        return Harness(tokens: tokens, http: http, stub: stub, identity: identity)
    }

    /// When the access token has expired and refresh fails because the server
    /// is unreachable, the request must surface the network error instead of
    /// synthesizing a 401 ("Session expired"), and the saved session must stay.
    func testUnreachableRefreshWithExpiredBearerSurfacesNetworkErrorAndKeepsSession() async throws {
        let (expiry, observer) = observeSessionExpiry()
        defer { NotificationCenter.default.removeObserver(observer) }
        let expired = Self.jwt("expired", expiresIn: -60)

        for flow in Flow.allCases {
            let h = try await harness(
                accessToken: expired,
                refreshReply: { _ in throw URLError(.cannotConnectToHost) }
            )

            do {
                _ = try await h.send(flow)
                XCTFail("expected a network error: \(flow)")
            } catch HTTPError.network(let underlying, let duringRefresh) {
                XCTAssertEqual((underlying as? URLError)?.code, .cannotConnectToHost, "\(flow)")
                XCTAssertTrue(duringRefresh, "\(flow)")
            } catch {
                XCTFail("expected HTTPError.network, got \(error): \(flow)")
            }

            XCTAssertEqual(h.stub.requests.map(\.path), ["/api/v2/auth/refresh"], "\(flow)")
            let access = await h.tokens.getAccessToken()
            let refresh = await h.tokens.getRefreshToken()
            XCTAssertEqual(access, expired, "\(flow)")
            XCTAssertEqual(refresh, "refresh", "\(flow)")
        }
        XCTAssertEqual(expiry.value, 0)
    }

    /// A still-valid bearer inside the proactive refresh margin must still be
    /// sent when the proactive refresh hits a transport error.
    func testUnreachableRefreshWithValidNearExpiryBearerStillSendsRequest() async throws {
        let closing = Self.jwt("closing", expiresIn: 20)

        for flow in Flow.allCases {
            let h = try await harness(
                accessToken: closing,
                refreshReply: { _ in throw URLError(.timedOut) },
                resourceReply: { request in
                    request.header("Authorization") == "Bearer \(closing)" ? .json("{}") : .status(401)
                }
            )

            let response = try await h.send(flow)
            XCTAssertEqual(response.statusCode, 200, "\(flow)")
            XCTAssertEqual(h.stub.requests.map(\.path), ["/api/v2/auth/refresh", Self.resourcePath], "\(flow)")
            let access = await h.tokens.getAccessToken()
            XCTAssertEqual(access, closing, "\(flow)")
        }
    }

    /// A cancelled waiter sharing a failing refresh flight must throw
    /// `CancellationError`, while the live waiter still gets the network error.
    func testCancelledWaiterOnFailingSharedRefreshThrowsCancellation() async throws {
        let expired = Self.jwt("expired", expiresIn: -60)

        for flow in Flow.allCases {
            let refreshStarted = AsyncGate()
            let releaseRefresh = AsyncGate()
            let joined = AsyncGate()
            let h = try await harness(
                accessToken: expired,
                refreshReply: { _ in
                    refreshStarted.signal()
                    await releaseRefresh.wait()
                    throw URLError(.cannotConnectToHost)
                },
                refreshFlightJoinObserver: { _ in joined.signal() }
            )

            let live = Task { try await h.send(flow) }
            await refreshStarted.wait()
            let cancelled = Task { try await h.send(flow) }
            await joined.wait()
            cancelled.cancel()
            releaseRefresh.signal()

            do {
                _ = try await cancelled.value
                XCTFail("expected cancellation: \(flow)")
            } catch is CancellationError {
                // Expected.
            } catch {
                XCTFail("expected CancellationError, got \(error): \(flow)")
            }

            do {
                _ = try await live.value
                XCTFail("expected a network error: \(flow)")
            } catch HTTPError.network(let underlying, let duringRefresh) {
                XCTAssertEqual((underlying as? URLError)?.code, .cannotConnectToHost, "\(flow)")
                XCTAssertTrue(duringRefresh, "\(flow)")
            } catch {
                XCTFail("expected HTTPError.network, got \(error): \(flow)")
            }
        }
    }

    /// If an identity transition starts while a refresh flight is failing, the
    /// waiting request must see `requestIdentityChanged` rather than the old
    /// server's network error.
    func testSupersededRefreshFlightThrowsIdentityChangedInsteadOfNetworkError() async throws {
        let expired = Self.jwt("expired", expiresIn: -60)

        for flow in Flow.allCases {
            let refreshStarted = AsyncGate()
            let releaseRefresh = AsyncGate()
            let h = try await harness(
                accessToken: expired,
                refreshReply: { _ in
                    refreshStarted.signal()
                    await releaseRefresh.wait()
                    throw URLError(.cannotConnectToHost)
                }
            )

            let request = Task { try await h.send(flow) }
            await refreshStarted.wait()
            let startedLease = await h.http.beginIdentityTransition()
            let lease = try XCTUnwrap(startedLease, "\(flow)")
            releaseRefresh.signal()

            do {
                _ = try await request.value
                XCTFail("expected requestIdentityChanged: \(flow)")
            } catch HTTPError.requestIdentityChanged {
                // Expected.
            } catch {
                XCTFail("expected HTTPError.requestIdentityChanged, got \(error): \(flow)")
            }
            await h.http.endIdentityTransition(lease)
        }
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !signaled else { return [] }
            signaled = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadySignaled = lock.withLock { () -> Bool in
                if signaled { return true }
                waiters.append(continuation)
                return false
            }
            if alreadySignaled {
                continuation.resume()
            }
        }
    }
}

private final class ExpiryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() { lock.withLock { count += 1 } }
}
