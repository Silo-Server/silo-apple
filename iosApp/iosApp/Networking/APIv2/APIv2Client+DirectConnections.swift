import Foundation

/// What `POST /api/v2/direct-connections/enrollment` answers with.
struct APIv2DirectConnectionEnrollment: Decodable, Sendable {
    /// The engine's credential for the coordination operations. Secret: never
    /// logged, and held only until the engine has it.
    let ticket: String
    /// End of the enrollment lease and of the ticket.
    let expiresAt: Date
}

/// The Direct connections operations a login session calls
/// (`docs/direct-connections-api.md` in silo-server). All three are
/// profile-scoped, so each needs a selected profile, and each names this
/// device in the `X-Silo-Device-Id` header `HTTPClient` puts on every request.
extension APIv2Client {
    static let directConnectionsCapabilityPath = "/api/v2/capabilities/direct-connections"
    static let directConnectionsEnrollmentPath = "/api/v2/direct-connections/enrollment"

    /// `GET /api/v2/capabilities/direct-connections`, answered with 200. The
    /// result is the document's bytes as the server sent them: the Silo
    /// Direct bundle reads the document, and the app only carries it.
    func directConnectionsCapabilityDocument(auth: CapturedOrdinaryRequestAuth) async throws -> Data {
        let raw = try await ownedRequest(method: "GET", path: Self.directConnectionsCapabilityPath, auth: auth)
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return raw.data
    }

    /// `POST /api/v2/direct-connections/enrollment`, answered with 200:
    /// enrolls this device's engine, or renews its lease, and returns the
    /// engine's ticket. `nodeKey` and `connectionPath` come from the bundle's
    /// `enroll` action. Enrolling the same device and key again renews the
    /// lease, so the request is safe to send again.
    func enrollDirectConnectionDevice(nodeKey: String, connectionPath: String,
                                      auth: CapturedOrdinaryRequestAuth) async throws -> APIv2DirectConnectionEnrollment {
        struct Body: Encodable {
            let nodeKey: String
            let connectionPath: String
        }
        let body = try Self.snakeCaseEncoder.encode(Body(nodeKey: nodeKey, connectionPath: connectionPath))
        let raw = try await ownedRequest(method: "POST", path: Self.directConnectionsEnrollmentPath, body: body, auth: auth)
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(APIv2DirectConnectionEnrollment.self, from: raw.data)
    }

    /// `DELETE /api/v2/direct-connections/enrollment`, answered with 204:
    /// withdraws this device's enrollment. A device with none also gets 204.
    func withdrawDirectConnectionDevice(auth: CapturedOrdinaryRequestAuth) async throws {
        let raw = try await ownedRequest(method: "DELETE", path: Self.directConnectionsEnrollmentPath, auth: auth)
        guard raw.statusCode == 204 else { throw APIv2Error.httpStatus(raw.statusCode) }
    }
}
