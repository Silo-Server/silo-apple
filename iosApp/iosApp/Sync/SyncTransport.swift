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
private final class SyncRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct SyncTransport {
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
        guard !base.hasSuffix("/"), !base.contains("\\"), !base.contains("%"),
              var address = URLComponents(string: base, encodingInvalidCharacters: false),
              ["https", "http"].contains(address.scheme), let host = address.host, !host.isEmpty,
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil,
              !address.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              address.port.map({ (1...65535).contains($0) }) ?? true else { throw SyncFailure.malformed }
        guard let scheme = address.scheme else { throw SyncFailure.malformed }
        let port = address.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        if upgrade {
            guard address.scheme == "http", pin != nil else { throw SyncFailure.malformed }
            address.scheme = "https"
            if address.port == nil { address.port = 80 }
        }
        guard let destination = address.string else { throw SyncFailure.malformed }
        self.destination = destination
        self.server = service ? nil : SyncServerSession(pin: pin, reached: reached, upgrade: upgrade)
        self.base = base
        self.origin = "\(scheme)://\(host.lowercased())\(port)"
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await (server?.session ?? Self.session).data(for: request) }
        catch {
            if server?.trust.mismatch == true { throw SyncFailure.serverKeyChanged }
            throw error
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
        if let body {
            request.httpBody = try body.syncData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if path == ServerIdentity.identityPath { request.timeoutInterval = ServerIdentity.probeTimeout }
        let (bytes, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, http.url == url else { throw SyncFailure.identity }
        if http.statusCode == 304 { return [:] }
        guard (200...299).contains(http.statusCode) else {
            if path == "/v1/records", http.statusCode == 403,
               (try? bytes.syncObject["error"] as? SyncJSON)?["code"] as? String == "app_check_failed" {
                throw SyncFailure.appCheckRequired
            }
            if path.hasPrefix("/api/v2/auth/"), let problem = try? JSONDecoder().decode(APIv2Problem.self, from: bytes),
               problem.status == http.statusCode {
                switch problem.identifier {
                case "signature_invalid": throw SyncFailure.signatureInvalid
                case "provider_unavailable": throw SyncFailure.providerUnavailable
                case "provider_sign_in_required": throw SyncFailure.providerRenewal
                case "local_login_disabled": throw SyncFailure.renewSignIn
                case "not_permitted": throw SyncFailure.providerDenied
                case "key_denied": throw SyncFailure.approvalDenied
                default: break
                }
            }
            throw SyncFailure.server(http.statusCode)
        }
        guard bytes.count <= 1_048_576 else { throw SyncFailure.tooLarge }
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
            address = text
            code = try Data(syncEncoded: parts[1], length: 32).syncEncoded
        } else {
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
            address = text
            code = try decode(parts[1]).syncEncoded
        }
        _ = try SyncTransport(serverAddress: address)
    }
}
