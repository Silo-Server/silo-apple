#if os(iOS)
import Foundation

/// A sealed select and hello have already consumed frame one on each side.
/// Continue with the same relay and let the companion own all account decisions.
struct SyncTVSender {
    let name: String
    let platform: String
    let state: PairingReceiverState
    let greeting: PairingMessage

    init(_ hello: SyncJSON) throws {
        name = try hello.syncString("tvName")
        platform = try hello.syncString("tvPlatform")
        guard let state = PairingReceiverState(rawValue: try hello.syncString("state")) else {
            throw SyncFailure.malformed
        }
        self.state = state
        greeting = try .hello(tvName: name, tvDeviceId: hello.syncString("tvDeviceId"),
                              state: state, supportedVersions: [2])
    }

    @MainActor func start(on relay: SyncRelay, store: SyncStore) -> CompanionPairingCoordinator {
        let session = SyncLANReceiver(relay: relay, greeting: greeting)
        let coordinator = CompanionPairingCoordinator(
            channel: session, stream: session.stream, tvName: name,
            isRoku: platform == "roku", acceptsSeveralAccounts: state == .setup,
            accountLimit: state == .login ? 1 : nil, sealedPlatform: platform, store: store)
        coordinator.start()
        return coordinator
    }
}

/// Preserve the membership's pinned route and profile headers through approval.
@MainActor
struct SyncTVSession {
    private let server: SyncTransport
    private let headers: [String: String]
    private let local: Account
    let username: String

    init(store: SyncStore, member: SyncAccount, local: Account) async throws {
        let (server, headers) = try await store.removalSession(member)
        guard server.base == local.origin, server.base.hasPrefix("https://") else { throw SyncFailure.identity }
        let fields = try await server.request("GET", "/api/v2/auth/device/capability")
        let capability = try HTTPClient.makeJSONDecoder().decode(APIv2DeviceCapability.self, from: fields.syncData)
        guard capability.offersDeviceSignIn, capability.supportsSessionBinding else { throw SyncFailure.unsupported }
        self.server = server
        self.headers = headers
        self.local = local
        username = local.username ?? member.username
        try checkSession()
    }

    private func checkSession() throws {
        guard let current = try AccountStore.shared.account(local.localAccountId, onServer: local.serverId),
              current.isSignedIn, current.epoch == local.epoch, current.serverUserId == local.serverUserId,
              let token = current.accessToken, headers["Authorization"] == "Bearer " + token
        else { throw SyncFailure.changed }
    }

    func lookup(code: String) async throws -> DeviceLookupResponse {
        try checkSession()
        guard DeviceUserCode.isComplete(code) else { throw SyncFailure.malformed }
        let response = try await server.request("GET", "/api/v2/auth/device?code=" + DeviceUserCode.normalized(code),
                                                headers: headers)
        return try HTTPClient.makeJSONDecoder().decode(APIv2DeviceLookup.self, from: response.syncData).presentation
    }

    func approve(code: String) async throws {
        try checkSession()
        let response = try await server.request("POST", "/api/v2/auth/device/approve", headers: headers,
                                                body: ["code": code])
        guard response["status"] as? String == "approved" else { throw SyncFailure.unavailable }
    }
}
#endif
