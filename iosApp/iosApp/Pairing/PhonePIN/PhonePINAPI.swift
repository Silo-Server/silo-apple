import Foundation

/// `POST /api/v2/pin-requests` (201). `code` is not kept: it is inside
/// `verificationUri`, which is a secret and goes nowhere but the QR code.
struct PINRequestStarted: Decodable, Equatable, Sendable {
    /// Sent back exactly as received: the server matches its own spelling,
    /// which `UUID.uuidString` would change.
    let id: String
    let verificationUri: String
    let expiresIn: Int
    let pollAfter: Int
}

/// The waiting device's poll (`GET /api/v2/pin-requests/{id}`).
struct PINRequestState: Decodable, Equatable, Sendable {
    /// `pending`, `approved`, `failed`, `canceled` or `expired`.
    let status: String
    let pollAfter: Int?
    let profileToken: String?
}

/// What a phone may see of a waiting device.
struct PINRequestSummary: Decodable, Equatable, Sendable {
    let status: String
    let profileName: String
    let deviceName: String

    var isPending: Bool { status == "pending" }
}

/// The answer to one PIN check.
struct PINRequestCheck: Decodable, Equatable, Sendable {
    let valid: Bool
    /// `pending`, `approved`, or `failed` after the fifth wrong PIN.
    let status: String
}

/// How a phone names a waiting request.
enum PhonePINTarget: Equatable, Sendable {
    /// From a nearby TV's announcement: needs a sign-in of the same account.
    case request(id: String, account: CompanionAccountChoice)
    /// From the QR code's link: the code is the permission.
    case code(String)
}

/// The phone's side of PIN requests, against one saved server named
/// explicitly (it need not be the active one). Nothing here retries: every
/// check counts against the profile's attempts.
protocol PhonePINChecking: Sendable {
    func summary(serverURL: String, target: PhonePINTarget) async throws -> PINRequestSummary
    func verify(serverURL: String, target: PhonePINTarget, pin: String) async throws -> PINRequestCheck
}

struct PhonePINAPI: PhonePINChecking {
    enum Failure: Error, Equatable {
        /// Unknown, replaced or ended request, or a damaged code.
        case ended
        case limited(retryAfter: TimeInterval?)
        /// The account has to sign in again.
        case signedOut
        case unavailable
    }

    /// Its own session: a PIN, a code or a bearer sent over HTTPS must not
    /// follow a redirect onto plain HTTP.
    private static let secureSession = URLSession(
        configuration: .ephemeral, delegate: InsecureRedirectRefusingDelegate.shared, delegateQueue: nil)

    private static let path = "/api/v2/pin-requests"
    var session: URLSession = Self.secureSession
    var bearer: @Sendable (CompanionAccountChoice) async -> ApproverBearer = {
        await LiveTVApprovalAPI().bearer(serverId: $0.serverId, localAccountId: $0.localAccountId)
    }

    func summary(serverURL: String, target: PhonePINTarget) async throws -> PINRequestSummary {
        switch target {
        case .request(let id, let account):
            try await send("GET", serverURL, "/\(id)/summary", account: account)
        case .code(let code):
            try await send("POST", serverURL, "/lookup", body: ["code": code])
        }
    }

    func verify(serverURL: String, target: PhonePINTarget, pin: String) async throws -> PINRequestCheck {
        switch target {
        case .request(let id, let account):
            try await send("POST", serverURL, "/\(id)/verify", account: account, body: ["pin": pin])
        case .code(let code):
            try await send("POST", serverURL, "/verify", body: ["code": code, "pin": pin])
        }
    }

    /// Withdraws a request of the login session `bearer` belongs to. Best
    /// effort, and outside `HTTPClient`: a sign-out or account switch closes
    /// that one to the outgoing session.
    func cancel(id: String, serverURL: String, bearer: String) async {
        guard var request = Self.request("DELETE", serverURL, "/\(id)") else { return }
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: request)
    }

    private static func request(_ method: String, _ serverURL: String, _ suffix: String) -> URLRequest? {
        guard let url = URL(string: ServerRegistry.normalize(url: serverURL) + path + suffix) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        AppleDeviceIdentity.current.applyHeaders(to: &request)
        return request
    }

    private func send<R: Decodable>(_ method: String, _ serverURL: String, _ suffix: String,
                                    account: CompanionAccountChoice? = nil, body: [String: String]? = nil) async throws -> R {
        guard var request = Self.request(method, serverURL, suffix) else { throw Failure.unavailable }
        if let account {
            let bearer = await bearer(account)
            guard let token = bearer.token else { throw bearer == .rejected ? Failure.signedOut : .unavailable }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.unavailable }
        switch http.statusCode {
        case 200: return try HTTPClient.makeJSONDecoder().decode(R.self, from: data)
        case 401, 403: throw Failure.signedOut
        case 404, 422: throw Failure.ended
        case 429: throw Failure.limited(retryAfter: http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init))
        default: throw Failure.unavailable
        }
    }
}
