import Foundation

/// Setup codes (contract C1): the one-time sign-in code a Silo web page puts
/// in a setup link or scan code. On `main` the app signs in with it through
/// the session redeem (`POST /api/v2/auth/app-codes/sign-in`), which answers
/// the same token pair as password sign-in and needs no app keys.
struct APIv2SetupCodeCapability: Decodable, Equatable {
    /// `POST /auth/app-codes/sign-in` (the session redeem) is served.
    var setupCodeSignIn: Bool?
    var setupCodes: Bool?
    /// Silo Sync enrollment is on, so `redeemAppCode` (the app-key redeem) works.
    var appCodes: Bool? = nil
    /// The deployment identity every signed payload names, the same as
    /// `GET /system/identity`. One-tap checks it against the server the app
    /// connected to before it offers a code.
    var serverId: String? = nil
}

/// How a setup code signs in, chosen from the server's capability alone
/// (contract C1, "Choosing a redeem"):
/// 1. `app_codes` and an app that supports Silo Sync: the app-key redeem.
/// 2. Otherwise, `setup_code_sign_in`: the session redeem. This is the
///    default, and it stays after Sync ships, for servers without Sync on.
/// 3. Neither: normal sign-in with the server filled in.
///
/// Nothing on the "Continue as …" screen depends on which one runs.
enum SetupCodeRedeem: Equatable {
    case appKey
    case session

    /// This build doesn't do Silo Sync, so the app-key redeem is never chosen.
    /// Sync sets this when it ships, and the session redeem keeps working
    /// where Sync is off.
    static let appSupportsSync = false

    static func choose(_ capability: APIv2SetupCodeCapability,
                       appSupportsSync: Bool = Self.appSupportsSync) -> SetupCodeRedeem? {
        if capability.appCodes == true, appSupportsSync { return .appKey }
        if capability.setupCodeSignIn == true { return .session }
        return nil
    }
}

/// `POST /api/v2/auth/app-codes/preview`: whose code it is, without spending
/// it. The server's name comes from public branding, its identity from the
/// capability document.
struct APIv2SetupCodePreview: Decodable, Equatable {
    let accountName: String
    let expiresIn: Int?
}

enum SetupCodeError: Error, Equatable {
    /// 404 `app_code_invalid`: unknown, used, expired, or refused for this
    /// account. Every refusal looks the same, by design.
    case invalid
    /// 429: the shared `key_sign_in` budget.
    case rateLimited
    /// 503 `dependency_unavailable`: the server couldn't run its provider
    /// or session checks. Try again later; this isn't a refusal.
    case unavailable
}

/// A session opened with a setup code may approve a TV sign-in and a
/// playback handoff for its own account (decided 21 Dec; silo-server#6525),
/// so the first TV can be set up from that phone. A server from before that
/// refuses both with 403 `setup_code_session_not_allowed` (or, older still,
/// `permission_denied`). Only that answer brings the "approve from another
/// device" explanation, so on current servers it never shows. The sign-in
/// answer doesn't say how a session was opened, so the refusal is the signal.
enum SetupCodeSession {
    static func refusedApproval(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error, problem.status == 403 else { return false }
        return problem.identifier == "setup_code_session_not_allowed" || problem.identifier == "permission_denied"
    }
}

extension APIv2Client {
    /// `GET /api/v2/auth/keys/capability`, read without credentials.
    func setupCodeCapability(expectedAccount: RefreshAccountIdentity) async throws -> APIv2SetupCodeCapability {
        try await gate()
        let response = try await mapErrors {
            try await http.requestData(method: "GET", path: "/api/v2/auth/keys/capability",
                expectedAccount: expectedAccount, sendsProfile: false)
        }
        guard response.statusCode == 200 else { throw APIv2Error.httpStatus(response.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2SetupCodeCapability.self, from: response.data)
    }

    /// `previewAppCode`: public, doesn't spend the code.
    /// With `redeem: .session` the preview applies exactly the refusals
    /// `signInWithAppCode` will (C1, from #6476's review), so it never says
    /// "Continue as" for a code the tap would refuse.
    func previewSetupCode(_ code: String, redeem: SetupCodeRedeem,
                          expectedAccount: RefreshAccountIdentity) async throws -> APIv2SetupCodePreview {
        let raw = try await setupCodePost(path: "/api/v2/auth/app-codes/preview", code: code,
                                          extra: redeem == .session ? ["redeem": "session"] : [:],
                                          expectedAccount: expectedAccount)
        let preview = try HTTPClient.makeJSONDecoder().decode(APIv2SetupCodePreview.self, from: raw.data)
        guard !preview.accountName.isEmpty else { throw APIv2Error.incompleteAuthResponse }
        return preview
    }

    /// `signInWithAppCode`: public and `non_retryable`, like `login`. Spends
    /// the code and answers `login`'s token pair.
    func signInWithSetupCode(_ code: String, expectedAccount: RefreshAccountIdentity) async throws -> APIv2LoginTokens {
        let raw = try await setupCodePost(path: "/api/v2/auth/app-codes/sign-in", code: code, expectedAccount: expectedAccount)
        let value = try HTTPClient.makeJSONDecoder().decode(APIv2LoginTokens.self, from: raw.data)
        guard !value.accessToken.isEmpty, !value.refreshToken.isEmpty, !value.user.id.isEmpty else {
            throw APIv2Error.incompleteAuthResponse
        }
        return value
    }

    /// One public dispatch with `{"code"}`. The code is never logged.
    private func setupCodePost(path: String, code: String, extra: [String: String] = [:],
                               expectedAccount: RefreshAccountIdentity) async throws -> HTTPRawResponse {
        try await gate()
        let body = try JSONSerialization.data(withJSONObject: extra.merging(["code": code]) { _, code in code })
        let response = try await mapErrors {
            // The refusals are answers this flow handles itself, not errors.
            try await http.requestData(method: "POST", path: path, body: body, quietStatuses: [404],
                acceptedStatuses: [404, 429, 503], expectedAccount: expectedAccount)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        switch response.statusCode {
        case 200: return response
        case 404: throw SetupCodeError.invalid
        case 429: throw SetupCodeError.rateLimited
        case 503: throw SetupCodeError.unavailable
        default: throw APIv2Error.httpStatus(response.statusCode)
        }
    }
}
