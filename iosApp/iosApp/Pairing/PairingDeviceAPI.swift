import Foundation

/// Seam over the device-authorization endpoints so the pairing coordinators
/// can be unit-tested against a scripted fake. `PairingDeviceAPI` is the
/// production conformer.
protocol PairingDeviceAuthorizing: Sendable {
    /// `binding` binds the request to a pairing session
    /// (`PairingSessionBinding.binding`); nil sends none.
    func start(serverURL: String, deviceName: String, devicePlatform: String, binding: String?) async throws -> DeviceLoginStartResponse
    /// `bindingSecret` is the session secret a bound request must be polled
    /// with (`PairingSessionBinding.secret`); nil sends none.
    func poll(serverURL: String, deviceCode: String, bindingSecret: String?) async throws -> APIv2DevicePoll
    func lookup(serverURL: String, bearer: String, userCode: String) async throws -> DeviceLookupResponse
    /// `nearby` says this app found the device on the local network and the
    /// person confirmed it there. Only companion pairing may say so, and only
    /// to a server whose capability has `nearby_approval`.
    func approve(serverURL: String, bearer: String, userCode: String, nearby: Bool) async throws
    /// Proves the second step for the bearer's session, which an account with
    /// two-step sign-in needs before `approve`.
    func verifySecondFactor(serverURL: String, bearer: String, answer: SecondFactorAnswer) async throws
    /// Withdraw a request the TV abandoned (`cancelDeviceLogin`). Callers
    /// go through `withdraw(serverURL:deviceCode:capability:)`.
    func cancel(serverURL: String, deviceCode: String) async throws
    /// The public device sign-in capability document.
    func capability(serverURL: String) async throws -> APIv2DeviceCapability
}

extension PairingDeviceAuthorizing {
    /// A request with no pairing-session binding.
    func start(serverURL: String, deviceName: String, devicePlatform: String) async throws -> DeviceLoginStartResponse {
        try await start(serverURL: serverURL, deviceName: deviceName, devicePlatform: devicePlatform, binding: nil)
    }

    func poll(serverURL: String, deviceCode: String) async throws -> APIv2DevicePoll {
        try await poll(serverURL: serverURL, deviceCode: deviceCode, bindingSecret: nil)
    }

    /// An approval of a typed, scanned or linked code.
    func approve(serverURL: String, bearer: String, userCode: String) async throws {
        try await approve(serverURL: serverURL, bearer: bearer, userCode: userCode, nearby: false)
    }

    /// The one withdraw policy for a device request a TV abandoned: send
    /// `cancelDeviceLogin` only when the server's capability says it exists,
    /// best effort, ignoring the answer. `capability` is nil when unknown or
    /// unreadable, which reads as no cancel route.
    func withdraw(serverURL: String, deviceCode: String, capability: APIv2DeviceCapability?) async {
        guard capability?.supportsCancel == true else { return }
        try? await cancel(serverURL: serverURL, deviceCode: deviceCode)
    }
}

/// Device-authorization calls issued against an EXPLICIT server base URL,
/// independent of the app's single active server. Used by both pairing sides:
/// the Receiver calls start/poll against a pushed URL (no auth); the Companion
/// calls lookup/approve against a chosen server (bearer = that server's token).
///
/// Every path is `/api/v2`. These requests bypass `APIv2Client` and its
/// recorded probe verdict (the target is not the active server), so a failure
/// is classified here the way `APIv2Client.mapErrors` does it: a problem
/// document becomes `APIv2Error.problem`, Go's plain 404 from a v1-only
/// server's legacy listener becomes `APIv2Error.serverUpdateRequired`, and any
/// other status becomes `APIv2Error.httpStatus`. Transport failures surface as
/// the `URLError` they are. Nothing here retries: start, poll and approve are
/// each dispatched once.
struct PairingDeviceAPI: PairingDeviceAuthorizing {
    enum APIError: Error { case badURL }

    /// One session for every caller. It keeps bearers, codes and tokens off a
    /// redirect from HTTPS to plain HTTP.
    static let guardedSession = URLSession(
        configuration: .default, delegate: InsecureRedirectRefusingDelegate.shared, delegateQueue: nil
    )

    let session: URLSession

    init(session: URLSession = Self.guardedSession) {
        self.session = session
    }

    // MARK: Receiver (unauthenticated)

    func start(serverURL: String, deviceName: String, devicePlatform: String, binding: String?) async throws -> DeviceLoginStartResponse {
        try await start(
            serverURL: serverURL,
            request: DeviceLoginStartRequest(deviceName: deviceName, devicePlatform: devicePlatform, binding: binding)
        )
    }

    /// `POST /api/v2/auth/device/start` (`non_retryable`, 201).
    private func start(serverURL: String, request: DeviceLoginStartRequest) async throws -> DeviceLoginStartResponse {
        let value: APIv2DeviceStart = try await post(
            serverURL, "/api/v2/auth/device/start", bearer: nil, expectedStatus: 201,
            body: Self.encode(request)
        )
        return value.presentation
    }

    /// `POST /api/v2/auth/device/poll` (`non_retryable`). Tokens arrive once,
    /// on the first `approved` answer; the validated value is what the caller
    /// installs. A bound request is polled with its session secret; the
    /// server refuses it (403 `device_binding_mismatch`) otherwise.
    func poll(serverURL: String, deviceCode: String, bindingSecret: String?) async throws -> APIv2DevicePoll {
        var body = ["device_code": deviceCode]
        if let bindingSecret { body["binding_secret"] = bindingSecret }
        let value: APIv2DevicePoll = try await post(
            serverURL, "/api/v2/auth/device/poll", bearer: nil, expectedStatus: 200,
            body: JSONSerialization.data(withJSONObject: body)
        )
        return try value.validated()
    }

    /// `POST /api/v2/auth/device/cancel`, public and sent once. Servers that
    /// predate it answer 404, which the caller ignores.
    func cancel(serverURL: String, deviceCode: String) async throws {
        let _: APIv2DeviceCancel = try await post(
            serverURL, "/api/v2/auth/device/cancel", bearer: nil, expectedStatus: 200,
            body: JSONSerialization.data(withJSONObject: ["device_code": deviceCode])
        )
    }

    /// `GET /api/v2/auth/device/capability`, read without credentials.
    func capability(serverURL: String) async throws -> APIv2DeviceCapability {
        try await get(serverURL, "/api/v2/auth/device/capability", query: [:], bearer: nil)
    }

    func startRemotePlayback(
        serverURL: String,
        deviceName: String,
        devicePlatform: String
    ) async throws -> DeviceLoginStartResponse {
        try await start(serverURL: serverURL, request: DeviceLoginStartRequest(
            deviceName: deviceName,
            devicePlatform: devicePlatform,
            clientPurpose: "remote_playback",
            temporary: true
        ))
    }

    // MARK: Companion (authenticated with the chosen server's token)

    func lookup(serverURL: String, bearer: String, userCode: String) async throws -> DeviceLookupResponse {
        let value: APIv2DeviceLookup = try await get(serverURL, "/api/v2/auth/device", query: ["code": userCode], bearer: bearer)
        return value.presentation
    }

    /// `POST /api/v2/auth/device/approve`. Sent once with the chosen server's
    /// bearer and never replayed: this path has no refresh, and an answer lost
    /// in transit is reported as a failure rather than approved again.
    func approve(serverURL: String, bearer: String, userCode: String, nearby: Bool) async throws {
        var body: [String: Any] = ["code": userCode]
        if nearby { body["nearby"] = true }
        let value: APIv2DeviceDecision = try await post(
            serverURL, "/api/v2/auth/device/approve", bearer: bearer, expectedStatus: 200,
            body: JSONSerialization.data(withJSONObject: body)
        )
        guard value.status == "approved" else { throw APIv2Error.incompleteAuthResponse }
    }

    /// `POST /api/v2/account/second-factor/verify` (`non_retryable`), sent
    /// once: a code works once.
    func verifySecondFactor(serverURL: String, bearer: String, answer: SecondFactorAnswer) async throws {
        let request = try postRequest(serverURL, APIv2Client.verifySecondFactorPath, bearer: bearer, body: answer.body())
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch is URLError {
            throw SecondFactorError.unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw SecondFactorError.refusal(status: http.statusCode, data: data,
                retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
    }

    /// `POST /api/v2/auth/device/deny` ("Not now" on the approval card).
    func deny(serverURL: String, bearer: String, userCode: String) async throws {
        let value: APIv2DeviceDecision = try await post(
            serverURL, "/api/v2/auth/device/deny", bearer: bearer, expectedStatus: 200,
            body: JSONSerialization.data(withJSONObject: ["code": userCode])
        )
        guard value.status == "denied" else { throw APIv2Error.incompleteAuthResponse }
    }

    // MARK: Transport

    private static func encode(_ body: DeviceLoginStartRequest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(body)
    }

    private func get<R: Decodable>(_ serverURL: String, _ path: String, query: [String: String], bearer: String?) async throws -> R {
        guard var comps = URLComponents(string: serverURL.appending(path)) else { throw APIError.badURL }
        if !query.isEmpty {
            comps.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = comps.url else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(&request, bearer: bearer)
        return try await send(request, expectedStatus: 200)
    }

    private func post<R: Decodable>(
        _ serverURL: String,
        _ path: String,
        bearer: String?,
        expectedStatus: Int,
        body: Data
    ) async throws -> R {
        try await send(postRequest(serverURL, path, bearer: bearer, body: body), expectedStatus: expectedStatus)
    }

    private func postRequest(_ serverURL: String, _ path: String, bearer: String?, body: Data) throws -> URLRequest {
        guard let url = URL(string: serverURL.appending(path)) else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        applyHeaders(&request, bearer: bearer)
        return request
    }

    private func applyHeaders(
        _ request: inout URLRequest,
        bearer: String?
    ) {
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        AppleDeviceIdentity.current.applyHeaders(to: &request)
    }

    private func send<R: Decodable>(_ request: URLRequest, expectedStatus: Int) async throws -> R {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let decoder = HTTPClient.makeJSONDecoder()
        guard (200..<300).contains(http.statusCode) else {
            if var problem = try? decoder.decode(APIv2Problem.self, from: data) {
                problem.retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw APIv2Error.problem(problem)
            }
            // Every path here is `/api/v2`, so Go's plain 404 can only come
            // from a v1-only server's legacy listener.
            if http.statusCode == 404, APIv2Probe.isLegacyNotFound(body: String(data: data, encoding: .utf8)) {
                throw APIv2Error.serverUpdateRequired
            }
            throw APIv2Error.httpStatus(http.statusCode)
        }
        guard http.statusCode == expectedStatus else { throw APIv2Error.incompleteAuthResponse }
        return try decoder.decode(R.self, from: data)
    }
}
