import Foundation

/// Outcome of the one-shot v2 contract probe.
enum APIv2ProbeResult: Sendable, Equatable {
    /// The server serves API v2; `info` is its contract identity.
    case v2(APIv2SystemInfo)
    /// A v1-only alpha server: the legacy listener answered `/api/v2/*` with
    /// its plain 404. The client must be pointed at an updated server.
    case updateServer
    /// Silo's Jellyfin compatibility listener answered instead of the main Silo
    /// server API (either via the explicit `jellyfin_compat_endpoint` problem
    /// or via `/Branding/Configuration` on servers that predate it).
    case jellyfinCompatEndpoint
    /// Any other outcome. None of these mean "old server", and none of them
    /// enable a v1 path.
    case failure(APIv2ProbeFailure)
}

enum APIv2ProbeFailure: Sendable, Equatable {
    case timeout
    case tls
    case transport
    /// The server answered with a non-2xx status other than the legacy 404.
    case httpStatus(Int)
    /// 2xx, but the body is not a v2 info document (proxy HTML, malformed
    /// JSON, missing members).
    case malformedResponse
    /// A syntactically valid info document for a different API major.
    case unexpectedContract(apiMajor: Int)
}

/// Asks a server for `GET /api/v2/system/info` once and classifies the
/// answer per the compatibility rule (docs/architecture/api-contract.md,
/// "Client contract adoption"): only a syntactically valid info document
/// counts as v2, and only the legacy listener's 404 counts as update-server.
///
/// Called once when a server connection is established or its cached
/// identity is refreshed — never per request.
struct APIv2Probe: Sendable {
    static let path = "/api/v2/system/info"

    /// Unauthenticated Jellyfin branding endpoint served by Silo's compatibility listener.
    static let brandingConfigurationPath = "/Branding/Configuration"

    /// Problem identifier returned by Silo's Jellyfin compatibility listener for native v2 paths.
    static let jellyfinCompatEndpointProblem = "jellyfin_compat_endpoint"

    /// Fixed disclaimer emitted by Silo's Jellyfin compatibility listener.
    static let jellyfinCompatDisclaimer = "Silo provides Jellyfin-compatible app support"

    /// The exact body Go's `http.NotFound` writes, which is what a v1-only
    /// alpha server's legacy listener returns for any `/api/v2/*` path.
    static let legacyNotFoundBody = "404 page not found"

    private let httpClient: HTTPClient

    init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    func probe(serverURL: String) async -> APIv2ProbeResult {
        do {
            let info: APIv2SystemInfo = try await httpClient.getUnauthenticated(
                serverURL: serverURL,
                path: Self.path,
                quietStatuses: [404]
            )
            guard info.apiMajor == 2 else {
                return .failure(.unexpectedContract(apiMajor: info.apiMajor))
            }
            return .v2(info)
        } catch HTTPError.http(let statusCode, let body) {
            if statusCode == 404 {
                if Self.isJellyfinCompatProblem(body: body) {
                    return .jellyfinCompatEndpoint
                }
                switch await checkSiloJellyfinCompat(serverURL: serverURL) {
                case .matched:
                    return .jellyfinCompatEndpoint
                case .inconclusive(let failure):
                    if Self.isLegacyNotFound(body: body) {
                        return .failure(failure)
                    }
                    return .failure(.httpStatus(statusCode))
                case .notMatched:
                    if Self.isLegacyNotFound(body: body) {
                        return .updateServer
                    }
                }
            }
            return .failure(.httpStatus(statusCode))
        } catch HTTPError.decodingFailed {
            // Covers 200 with an HTML body (a proxy or captive portal), malformed
            // JSON, and a JSON body missing required members.
            return .failure(.malformedResponse)
        } catch HTTPError.network(let underlying, _) {
            return .failure(Self.classify(underlying))
        } catch {
            return .failure(.transport)
        }
    }

    enum BrandingCheckResult: Sendable, Equatable {
        case matched
        case notMatched
        case inconclusive(APIv2ProbeFailure)
    }

    /// Checks unauthenticated `GET /Branding/Configuration` so Silo servers
    /// that predate the explicit `jellyfin_compat_endpoint` problem (or sit
    /// behind a proxy rewriting 404 pages) are still recognized as Silo's
    /// Jellyfin compatibility listener rather than a v1-only Silo server.
    ///
    /// Transient transport/server failures return `.inconclusive` so the probe
    /// does not falsely classify the server as `.updateServer`.
    func checkSiloJellyfinCompat(serverURL: String) async -> BrandingCheckResult {
        do {
            let branding: JellyfinBrandingConfiguration = try await httpClient.getUnauthenticated(
                serverURL: serverURL,
                path: Self.brandingConfigurationPath,
                quietStatuses: [404]
            )
            return branding.loginDisclaimer?.contains(Self.jellyfinCompatDisclaimer) == true
                ? .matched
                : .notMatched
        } catch HTTPError.decodingFailed {
            // A v1-only Silo server with an embedded web UI serves 200 HTML
            // for unknown non-/api paths, which is definitively not Jellyfin
            // branding JSON.
            return .notMatched
        } catch HTTPError.http(let statusCode, _) {
            if statusCode == 408 {
                return .inconclusive(.timeout)
            }
            if statusCode == 429 || (500...599).contains(statusCode) {
                return .inconclusive(.httpStatus(statusCode))
            }
            return .notMatched
        } catch HTTPError.network(let underlying, _) {
            return .inconclusive(Self.classify(underlying))
        } catch {
            return .inconclusive(.transport)
        }
    }

    func isSiloJellyfinCompat(serverURL: String) async -> Bool {
        await checkSiloJellyfinCompat(serverURL: serverURL) == .matched
    }

    static func isJellyfinCompatProblem(body: String?) -> Bool {
        guard let body, let data = body.data(using: .utf8),
              let problem = try? HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: data) else {
            return false
        }
        return problem.identifier == jellyfinCompatEndpointProblem
    }

    private struct JellyfinBrandingConfiguration: Decodable {
        let loginDisclaimer: String?

        enum CodingKeys: String, CodingKey {
            case loginDisclaimer = "LoginDisclaimer"
        }
    }

    /// The 404 rule: a 404 is update-server only when its body is exactly the
    /// text Go's `http.NotFound` writes (`"404 page not found"`, optional
    /// trailing newline). A 404 carrying anything else — an HTML error page
    /// from a reverse proxy, a JSON problem from some other service, an empty
    /// body — is an ordinary HTTP failure: it does not prove a Silo v1 server
    /// answered, so it must not tell the user to update one.
    static func isLegacyNotFound(body: String?) -> Bool {
        guard let body else { return false }
        return body == legacyNotFoundBody || body == legacyNotFoundBody + "\n"
    }

    private static func classify(_ error: Error) -> APIv2ProbeFailure {
        guard let urlError = error as? URLError else { return .transport }
        switch urlError.code {
        case .timedOut:
            return .timeout
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired:
            return .tls
        default:
            return .transport
        }
    }
}
