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
    /// What the next start should name, and whether to send one at all. May
    /// wait a short time the bundle sets; on a Direct-only device it waits
    /// for enrollment and a ready path.
    func mediaTransport() async throws -> SiloDirect.TransportAdvice
    /// Takes a `playback_plan` as received and returns the route to play it
    /// by. A Direct plan's media URLs come back as loopback URLs, and the
    /// gateway sends `authorization` on every request of the route.
    func openPlan(_ plan: Data, authorization: SiloDirect.MediaAuthorization) async throws -> SiloDirect.PlanRoute
    /// Ends the open `route` names, and no other.
    func closePlan(_ route: SiloDirect.PlanRoute) async
    /// Gives a live open a new media authorization. Throws `.stale` when the
    /// route is no longer live.
    func updateAuthorization(_ route: SiloDirect.PlanRoute, _ authorization: SiloDirect.MediaAuthorization) async throws
    /// Retires an action the app declines, or one plan's entry of a
    /// `reopen_plans` action.
    func dismissAction(_ actionID: String, planID: String?) async throws
    /// The status now. An action a failed call raised is already in it.
    func status() async throws -> SiloDirect.Status
    /// Takes a finished speed reading: a speed test's, or the answer to a
    /// `regular_sample` action.
    func recordReading(_ reading: SiloDirect.Reading) async throws
    /// Waits for a direct path and returns the loopback URL of one speed
    /// test download of `sizeBytes`. Throws `.notReady` when no direct path
    /// came up, and at once while the Local route is in use.
    func openProbe(sizeBytes: Int64, authorization: SiloDirect.MediaAuthorization) async throws -> SiloDirect.ProbeRoute
    /// Answers a `regular_sample` action that produced no reading.
    func sampleFailed(sampleID: String) async throws
    /// Whether this client plays a gateway plan while the app is in the
    /// background. Without the claim the gateway closes when the app leaves
    /// the foreground, and the open plans are listed for reopening after.
    func setBackgroundMedia(_ playing: Bool) async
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
        let document = try await SiloAPI.shared.apiV2Client.directConnectionsCapabilityDocument(auth: auth)
        #if DEBUG
        if CommandLine.arguments.contains("-debugDirectNoPath") { return Self.namingNoHost(in: document) }
        #endif
        return document
    }

    #if DEBUG
    /// `-debugDirectNoPath`, for measuring: the document with a key no host
    /// has in place of each host's. The device enrolls and its engine runs
    /// as on any network, and finds no path, which is what a network
    /// without a direct one looks like to the app. A document that does
    /// not parse, or names no hosts, is passed on as it is.
    private static func namingNoHost(in document: Data) -> Data {
        guard var body = (try? JSONSerialization.jsonObject(with: document)) as? [String: Any],
              let hosts = body["hosts"] as? [[String: Any]] else { return document }
        let unknownKey = "nodekey:" + String(repeating: "5a", count: 32)
        body["hosts"] = hosts.map { host in
            var host = host
            host["node_key"] = unknownKey
            return host
        }
        return (try? JSONSerialization.data(withJSONObject: body)) ?? document
    }
    #endif

    func enroll(nodeKey: String, connectionPath: String,
                auth: CapturedOrdinaryRequestAuth) async throws -> APIv2DirectConnectionEnrollment {
        try await SiloAPI.shared.apiV2Client.enrollDirectConnectionDevice(
            nodeKey: nodeKey, connectionPath: connectionPath, auth: auth)
    }

    func withdraw(auth: CapturedOrdinaryRequestAuth) async throws {
        try await SiloAPI.shared.apiV2Client.withdrawDirectConnectionDevice(auth: auth)
    }
}
