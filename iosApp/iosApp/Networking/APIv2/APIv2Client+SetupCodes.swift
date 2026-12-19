import Foundation

/// Setup codes (contract C1): the one-time sign-in code a Silo web page puts
/// in a setup link or scan code. On `main` the app signs in with it through
/// the session redeem (`POST /api/v2/auth/app-codes/sign-in`), which answers
/// the same token pair as password sign-in and needs no app keys.
struct APIv2SetupCodeCapability: Decodable, Equatable {
    /// `POST /auth/app-codes/sign-in` is served.
    var setupCodeSignIn: Bool?
    var setupCodes: Bool?

    var offersOneTap: Bool { setupCodeSignIn == true }
}

/// `POST /api/v2/auth/app-codes/preview`: whose code it is, without spending it.
struct APIv2SetupCodePreview: Decodable, Equatable {
    let accountName: String
    let serverName: String?
    let serverId: String?
    let expiresIn: Int?
}

enum SetupCodeError: Error, Equatable {
    /// 404 `app_code_invalid`: unknown, used, expired, or refused for this
    /// account. Every refusal looks the same, by design.
    case invalid
    /// 429: the shared `key_sign_in` budget.
    case rateLimited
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
    func previewSetupCode(_ code: String, expectedAccount: RefreshAccountIdentity) async throws -> APIv2SetupCodePreview {
        let raw = try await setupCodePost(path: "/api/v2/auth/app-codes/preview", code: code, expectedAccount: expectedAccount)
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
    private func setupCodePost(path: String, code: String,
                               expectedAccount: RefreshAccountIdentity) async throws -> HTTPRawResponse {
        try await gate()
        let body = try JSONSerialization.data(withJSONObject: ["code": code])
        let response = try await mapErrors {
            try await http.requestData(method: "POST", path: path, body: body, expectedAccount: expectedAccount)
        }
        guard await tokenStore.refreshAccountIdentity() == expectedAccount else { throw HTTPError.requestIdentityChanged }
        switch response.statusCode {
        case 200: return response
        case 404: throw SetupCodeError.invalid
        case 429: throw SetupCodeError.rateLimited
        default: throw APIv2Error.httpStatus(response.statusCode)
        }
    }
}
