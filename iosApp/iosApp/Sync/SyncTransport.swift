import Foundation

enum SyncPlatform {
    #if os(iOS)
    static let id = "ios"
    static let name = "iPhone / iPad"
    #elseif os(macOS)
    static let id = "macos"
    static let name = "Mac"
    #else
    static let id = "tvos"
    static let name = "Apple TV"
    #endif

    static let hosted = "https://syncstore.siloserver.org"
    #if DEBUG
    static let page = "https://sync.dev.siloserver.org"
    static let store = "https://syncstore.dev.siloserver.org"
    static let relay = "https://pair.dev.siloserver.org"
    #else
    static let page = "https://sync.siloserver.org"
    static let store = hosted
    static let relay = "https://pair.siloserver.org"
    #endif

    static var now: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

/// Tokens belong to one base URL. Never let a redirect forward a device
/// token, a login session, an invitation or a recovery proof.
private class SyncRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// URLSession has no bytes(for:) equivalent for an upload task. A separate
/// session serializes these callbacks for the lifetime of one sealed upload.
private final class SyncUpload: SyncRedirectGuard, URLSessionDataDelegate, @unchecked Sendable {
    private let result = AsyncThrowingStream<(Data, URLResponse), Error>.makeStream()
    private var data = Data()

    func send(_ request: URLRequest, payload: Data, configuration: URLSessionConfiguration) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.uploadTask(with: request, from: payload)
        try Task.checkCancellation()
        task.resume()
        for try await response in result.stream { return response }
        throw CancellationError()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= SyncTransport.storeResponseLimit - data.count else {
            result.continuation.finish(throwing: SyncFailure.tooLarge)
            dataTask.cancel()
            return
        }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { result.continuation.finish(throwing: error) }
        else if let response = task.response {
            result.continuation.yield((data, response))
            result.continuation.finish()
        } else { result.continuation.finish(throwing: SyncFailure.identity) }
    }
}

struct SyncRelayLimit: Error {
    let seconds: Int

    init(retryAfter: String?) {
        guard let raw = retryAfter, raw.utf8.count <= 7,
              raw.utf8.allSatisfy({ (48...57).contains($0) }), let delay = Int(raw) else {
            seconds = 60
            return
        }
        seconds = min(86_400, max(1, delay))
    }
}

struct SyncTransport {
    // A store record, including all of its openers, has a 256 KiB read
    // limit. Server API responses and a full batch of relay frames can be larger.
    static let storeResponseLimit = 256 * 1024
    static let responseLimit = 1_048_576
    let base: String
    let origin: String
    private let server: SyncServerSession?
    let destination: String
    var proof: SyncAddress.Proof? { destination.hasPrefix("http://") ? .plain : server?.trust.proof }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 35
        return configuration
    }
    static let session = URLSession(configuration: configuration, delegate: SyncRedirectGuard(), delegateQueue: nil)

    init(_ base: String) throws {
        guard base.hasPrefix("https://") else { throw SyncFailure.malformed }
        try self.init(serverAddress: base, service: true)
    }

    init(serverAddress base: String, pin: Data? = nil, reached: Bool = false, upgrade: Bool = false, service: Bool = false) throws {
        let parsed = try SyncWireAddress(base)
        guard try parsed.serverAddress() == base,
              var address = URLComponents(string: base, encodingInvalidCharacters: false)
        else { throw SyncFailure.malformed }
        if upgrade {
            guard address.scheme == "http", pin != nil else { throw SyncFailure.malformed }
            address.scheme = "https"
            if address.port == nil { address.port = 80 }
        }
        guard let destination = address.string else { throw SyncFailure.malformed }
        self.destination = destination
        self.server = service ? nil : SyncServerSession(pin: pin, reached: reached, upgrade: upgrade)
        self.base = base
        self.origin = parsed.origin
    }

    // Some networks cannot reach the collection URL. Select the creation
    // path once, before the first write. Custom stores can omit create_path.
    static let explicitCreation = "/v1/records/create"
    static let collection = "/v1/records"

    static func creationPath(_ options: SyncJSON) throws -> String {
        guard let advertised = options["create_path"] else { return collection }
        guard advertised as? String == explicitCreation else { throw SyncFailure.malformed }
        return explicitCreation
    }

    func send(_ request: URLRequest, bounded: Bool = true,
              limit: Int = SyncTransport.responseLimit) async throws -> (Data, URLResponse) {
        let session = server?.session ?? Self.session
        do {
            guard bounded else { return try await session.data(for: request) }
            return try await Self.receive(request, on: session, limit: limit)
        } catch {
            if server?.trust.mismatch == true { throw SyncFailure.serverKeyChanged }
            throw error
        }
    }

    static func upload(_ request: URLRequest, payload: Data,
                       configuration: URLSessionConfiguration = SyncTransport.configuration) async throws -> (Data, URLResponse) {
        try await SyncUpload().send(request, payload: payload, configuration: configuration)
    }

    static func receive(_ request: URLRequest, on session: URLSession,
                        limit: Int = SyncTransport.responseLimit) async throws -> (Data, URLResponse) {
        // The streaming API may deliver trust and redirect challenges to
        // the task delegate. Keep the same policy as the owning session.
        let (bytes, response) = try await session.bytes(for: request, delegate: session.delegate as? URLSessionTaskDelegate)
        defer { bytes.task.cancel() }
        guard response.expectedContentLength <= limit else { throw SyncFailure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw SyncFailure.tooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    /// Only the effective HTTPS origin can use the server's certificate
    /// trust. An upgraded HTTP address can keep its original port.
    func avatarSession(for url: URL) -> URLSession {
        guard let server, let endpoint = URL(string: destination),
              endpoint.scheme == "https", url.scheme == endpoint.scheme,
              url.host?.lowercased() == endpoint.host?.lowercased(),
              (url.port ?? 443) == (endpoint.port ?? 443) else { return Self.session }
        return server.session
    }

    /// Only a conditional GET can be answered with 304. Anything else did not happen.
    static func acceptsNotModified(method: String, headers: [String: String]) -> Bool {
        method == "GET" && headers["If-None-Match"] != nil
    }

    static func serverFailure(path: String, status: Int, bytes: Data,
                              retryAfter: String? = nil, now: Date = .now) -> SyncFailure {
        if status == 429, path == collection || path.hasPrefix(collection + "/") ||
            path == "/v1/open" || path == "/v1/open/options",
           (try? bytes.syncObject["error"] as? SyncJSON)?["code"] as? String == "rate_limited" {
            // Keep capacity refusals and profile PIN lockouts separate. The
            // store gives whole seconds. Round up to the displayed second.
            guard let retryAfter, (1...7).contains(retryAfter.utf8.count),
                  retryAfter.utf8.allSatisfy({ (48...57).contains($0) }),
                  let seconds = Int(retryAfter), seconds > 0 else { return .rateLimited(until: nil) }
            return .rateLimited(until: Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970) + Double(seconds)))
        }
        guard path.hasPrefix("/api/v2/"), let problem = try? JSONDecoder().decode(APIv2Problem.self, from: bytes),
              problem.status == status else { return .server(status) }
        if path == "/api/v2/auth/app-codes/redeem" {
            switch (status, problem.identifier) {
            case (404, "app_code_invalid"): return .codeInvalid
            case (409, "capability_disabled"): return .codeUnavailable
            case (409, "conflict"):
                switch problem.errors?.first?.code {
                case "duplicate": return .codeNameTaken
                case "key_enrolled": return .codeKeyConflict
                default: break
                }
            default: break
            }
        }
        // A session can be refused before the server evaluates any PIN.
        if status == 403 {
            switch problem.identifier {
            case "profile_verification_required": return .profilePINRequired
            case "main_profile_required": return .primaryRequired
            case "permission_denied" where path == "/api/v2/auth/keys/enroll": return .sessionCannotManageKeys
            case "origin_mismatch": return .identity
            default: break
            }
        }
        guard path.hasPrefix("/api/v2/auth/") else { return .server(status) }
        switch problem.identifier {
        case "signature_invalid": return .signatureInvalid
        case "provider_unavailable": return .providerUnavailable
        case "provider_sign_in_required": return .providerRenewal
        case "local_login_disabled": return .renewSignIn
        case "not_permitted": return .providerDenied
        case "key_denied": return .approvalDenied
        default: return .server(status)
        }
    }

    @discardableResult
    func request(_ method: String, _ path: String, headers: [String: String] = [:],
                 body: SyncJSON? = nil) async throws -> SyncJSON {
        guard let url = URL(string: destination + path), path.hasPrefix("/") else { throw SyncFailure.malformed }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.allHTTPHeaderFields = headers
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload = try body?.syncData
        if payload != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if path == ServerIdentity.identityPath { request.timeoutInterval = ServerIdentity.probeTimeout }
        if path == "/v1/close", headers["Pair-Session"] != nil { request.timeoutInterval = 5 }
        let bytes: Data
        let response: URLResponse
        if server == nil, let payload, body?["sealed_list"] != nil {
            // A padded Sync record is a large, single-use upload. Give URLSession
            // its bytes directly and keep them out of the URLRequest body.
            (bytes, response) = try await Self.upload(request, payload: payload)
        } else {
            request.httpBody = payload
            let limit = server == nil && path != "/v1/receive" ? Self.storeResponseLimit : Self.responseLimit
            (bytes, response) = try await send(request, limit: limit)
        }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw SyncFailure.identity }
        if http.statusCode == 304 {
            guard Self.acceptsNotModified(method: method, headers: headers) else { throw SyncFailure.malformed }
            return [:]
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 429, headers["Pair-Session"] != nil,
               path == "/v1/open" || path == "/v1/receive" {
                throw SyncRelayLimit(retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            if http.statusCode == 429, path.hasPrefix("/api/v2/profiles/"), path.hasSuffix("/verify-pin") {
                let delay = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                throw ProfileTransitionError.pinLockedOut(retryAfter: delay)
            }
            if (path == Self.collection || path == Self.explicitCreation), http.statusCode == 403,
               (try? bytes.syncObject["error"] as? SyncJSON)?["code"] as? String == "app_check_failed" {
                throw SyncFailure.appCheckRequired
            }
            throw Self.serverFailure(path: path, status: http.statusCode, bytes: bytes,
                                     retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
        }
        return try bytes.isEmpty ? [:] : bytes.syncObject
    }
}

struct SyncJoin: Equatable {
    let address: String
    let code: String

    init(_ input: String) throws {
        let prefixes = ["https://siloserver.org/join#v1.", "silo://join#v1."]
        if let prefix = prefixes.first(where: { input.hasPrefix($0) }) {
            let parts = input.dropFirst(prefix.count).components(separatedBy: ".")
            guard parts.count == 2, let text = String(data: try Data(syncEncoded: parts[0]), encoding: .utf8)
            else { throw SyncFailure.malformed }
            try self.init(address: text, code: Data(syncEncoded: parts[1], length: 32))
        } else {
            try self.init(scan: input)
        }
    }

    private init(address: String, code: Data) throws {
        guard try SyncWireAddress(address).serverAddress() == address else { throw SyncFailure.malformed }
        self.address = address
        self.code = code.syncEncoded
    }

    init(scan input: String) throws {
        guard input.utf8.count <= 331, input.utf8.starts(with: "SILOSCANA ".utf8) else { throw SyncFailure.malformed }
        let parts = input.components(separatedBy: " ")
        guard parts.count == 3, parts[0] == "SILOSCANA", parts[1].utf8.count == 64, parts[2].utf8.count <= 256
        else { throw SyncFailure.malformed }
        func decode(_ value: String) throws -> Data {
            let bytes = [UInt8](value.utf8)
            guard bytes.count.isMultiple(of: 2), bytes.allSatisfy({ (65...80).contains($0) })
            else { throw SyncFailure.malformed }
            return Data(stride(from: 0, to: bytes.count, by: 2).map { (bytes[$0] - 65) * 16 + (bytes[$0+1] - 65) })
        }
        guard let text = String(data: try decode(parts[2]), encoding: .utf8) else { throw SyncFailure.malformed }
        try self.init(address: text, code: decode(parts[1]))
    }
}
