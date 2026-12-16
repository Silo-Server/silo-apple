import Foundation
import SiloDirect

/// The part of the Silo Direct bundle's `SiloDirectClient` the app calls
/// (contract v1 in the silo-direct repository). ``DirectConnectionsCoordinator``
/// is the only caller; tests give it a fake.
protocol DirectConnectionsEngine: Sendable {
    /// The current status first, then the newest after each change.
    func statuses() -> AsyncStream<SiloDirect.Status>
    /// Takes the capability document as fetched.
    func setCapability(_ document: String) async throws
    func setConnectionPath(_ path: SiloDirect.ConnectionPath) async
    func setLocalRoute(_ active: Bool) async
    /// Answers an `enroll` action. Throws `.stale` when a newer one replaced it.
    func setTicket(enrollID: String, ticket: String, expiresAtUnixMs: Int64) async throws
    /// Answers an `enroll` action with the server's problem code, or an empty
    /// code when there was no answer.
    func enrollFailed(enrollID: String, code: String) async throws
    func noteIntent(_ intent: SiloDirect.Intent) async
    /// Ends the client. The node key stays stored under its storage key.
    func close() async
}

extension SiloDirectClient: DirectConnectionsEngine {}

/// The server calls Direct connections needs, each made with the account's
/// login session and a selected profile.
protocol DirectConnectionsServer: Sendable {
    /// The capability document's bytes as the server sent them.
    func capabilityDocument(auth: CapturedOrdinaryRequestAuth) async throws -> Data
    func enroll(nodeKey: String, connectionPath: String,
                auth: CapturedOrdinaryRequestAuth) async throws -> APIv2DirectConnectionEnrollment
    func withdraw(auth: CapturedOrdinaryRequestAuth) async throws
}

/// ``DirectConnectionsServer`` over `/api/v2`.
struct LiveDirectConnectionsServer: DirectConnectionsServer {
    func capabilityDocument(auth: CapturedOrdinaryRequestAuth) async throws -> Data {
        try await SiloAPI.shared.apiV2Client.directConnectionsCapabilityDocument(auth: auth)
    }

    func enroll(nodeKey: String, connectionPath: String,
                auth: CapturedOrdinaryRequestAuth) async throws -> APIv2DirectConnectionEnrollment {
        try await SiloAPI.shared.apiV2Client.enrollDirectConnectionDevice(
            nodeKey: nodeKey, connectionPath: connectionPath, auth: auth)
    }

    func withdraw(auth: CapturedOrdinaryRequestAuth) async throws {
        try await SiloAPI.shared.apiV2Client.withdrawDirectConnectionDevice(auth: auth)
    }
}
