import Foundation

/// Two-step sign-in on the v2 wire. See silo-server `docs/auth-api.md`.
///
/// Nothing here logs a challenge or a code: they travel only in request
/// bodies, which the transport never logs.
extension APIv2Client {
    static let secondFactorCapabilityPath = "/api/v2/auth/second-factor/capability"
    static let loginSecondFactorPath = "/api/v2/auth/login/second-factor"
    static let verifySecondFactorPath = "/api/v2/account/second-factor/verify"

    /// How long a pressed sign-in waits for the capability.
    static let submitCapabilityWait: TimeInterval = 1

    /// Whether `login` on `serverURL` accepts `second_factor`. False on a
    /// server without the operation, nil when the read failed.
    func acceptsSecondFactor(serverURL: String) async -> Bool? {
        do {
            let capability: APIv2SecondFactorCapability = try await http.getUnauthenticated(
                serverURL: serverURL, path: Self.secondFactorCapabilityPath,
                quietStatuses: [404], timeout: 5)
            return capability.signIn == true
        } catch HTTPError.http(statusCode: 404, _) {
            return false
        } catch {
            return nil
        }
    }

    func secondFactorSupport(serverURL: String) -> SecondFactorSupport {
        SecondFactorSupport(serverURL: serverURL, signIn: Task { await acceptsSecondFactor(serverURL: serverURL) })
    }

    /// `completeLoginSecondFactor`: `non_retryable` and public like `login`,
    /// so one dispatch with no bearer, and a 401 never starts a refresh.
    func completeLoginSecondFactor(_ pending: PendingSecondFactor,
                                   answer: SecondFactorAnswer) async throws -> APIv2LoginTokens {
        let response = try await sendSecondFactor(path: Self.loginSecondFactorPath,
            body: answer.body(challenge: pending.challenge), expectedAccount: pending.expectedAccount)
        return try Self.loginTokens(from: response)
    }

    /// `verifySecondFactor` under the active account: proves the second step
    /// for this session, so a refused action can be sent again. Sent once.
    func verifySecondFactor(_ answer: SecondFactorAnswer, expectedAccount: RefreshAccountIdentity) async throws {
        _ = try await sendSecondFactor(path: Self.verifySecondFactorPath, body: answer.body(),
            expectedAccount: expectedAccount)
    }

    private func sendSecondFactor(path: String, body: Data,
                                  expectedAccount: RefreshAccountIdentity) async throws -> HTTPRawResponse {
        try await gate()
        let response: HTTPRawResponse
        do {
            // Every status, because `Retry-After` is on the raw response only.
            response = try await http.requestData(method: "POST", path: path, body: body,
                acceptedStatuses: Set(300...599), expectedAccount: expectedAccount, sendsProfile: false)
        } catch HTTPError.network {
            throw SecondFactorError.unreachable
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        guard response.statusCode == 200 else {
            throw SecondFactorError.refusal(status: response.statusCode, data: response.data,
                retryAfter: response.header("retry-after"))
        }
        return response
    }
}
