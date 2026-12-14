import Foundation

/// Constants for the companion-pairing LAN protocol. Platform-neutral so
/// silo-android can mirror it (Android NSD + sockets).
enum PairingProtocol {
    /// Wire protocol version. Bump on any breaking change to message shapes.
    static let version = 1
    /// Bonjour service type the TV advertises and the phone browses for.
    static let serviceType = "_silopair._tcp"
    /// What a Roku advertises instead. Roku has no TLS on sockets an app
    /// listens on, so it takes the same messages over plain TCP; the
    /// separate type keeps phones that only dial TLS from offering it.
    /// silo-roku `docs/companion-pairing.md`.
    static let rokuServiceType = "_silopair-roku._tcp"

    /// Rollout gate for sign-in TVs: whether the TV sign-in screen
    /// advertises `st=login`. Both phone apps must accept `login` TVs before
    /// either TV advertises one; a phone that predates them offers a
    /// sign-in TV the setup chooser and pushes servers without an identity.
    /// On in every build: the iOS and Android phone apps that handle `login`
    /// have shipped.
    static let advertisesSignInTVs = true

    /// TXT keys. `st` is the receiver state; `srv` is the deployment
    /// identity of a `login` TV's server (absent for `setup`). `acct=1`
    /// says the TV accepts any number of `pushServer` messages in one
    /// session, the same server more than once included, and keeps each
    /// sign-in as its own account; without it a phone sends one account per
    /// server (an older Roku: one account in all). `lim=<n>`, optional and
    /// sent only by Roku, is the most sign-ins the TV can keep from one
    /// session.
    enum TXTKey {
        static let version = "v"
        static let name = "name"
        static let deviceId = "id"
        static let sessionNonce = "sid"
        static let state = "st"
        static let serverIdentity = "srv"
        static let acceptsAccounts = "acct"
        static let accountLimit = "lim"
    }
}

/// The TV's advertised state, carried in the Bonjour TXT record and in `Hello`.
enum PairingReceiverState: String, Codable, Equatable {
    /// Blank TV with no server configured — needs a URL pushed.
    case setup
    /// TV already has a server and shows its sign-in screen: it only needs
    /// an account signed in. Its TXT record carries `srv`, the deployment
    /// identity (`GET /api/v2/system/identity`) of that server. A phone
    /// offers it only when it holds a saved server with that verified
    /// identity, skips the server chooser, and pushes that server alone.
    /// The TV answers with the code it is already showing.
    case login
}

/// A message on the wire. Encoded as a JSON object with a `type`
/// discriminator and a `v` (version) field; per-type fields are flattened
/// alongside. Tokens NEVER appear in any message — the server delivers
/// those to the TV over HTTPS.
enum PairingMessage: Equatable {
    /// TV → phone, first message after the connection opens.
    case hello(tvName: String, tvDeviceId: String, state: PairingReceiverState, supportedVersions: [Int])
    /// phone → TV, one per chosen server. `serverIdentity` and `endpoints`
    /// are optional additions (protocol still v1): the deployment identity
    /// the phone verified at `serverURL`, and the other addresses the
    /// deployment offers, so a TV that cannot reach the phone's address can
    /// verify and use one it can. Older peers omit and ignore them.
    /// `accountName` is the username the phone will approve with, shown on
    /// the TV ("Signing in sam on Home") and never used for matching: it is
    /// an unverified LAN claim, and the account that signs in is the poll's.
    case pushServer(serverURL: String, serverName: String?, serverIdentity: String? = nil,
                    endpoints: [ServerEndpoint]? = nil, accountName: String? = nil)
    /// TV → phone, after the TV called device/start for a pushed server.
    /// `matchCode` is advisory display only; the phone re-fetches the
    /// authoritative match code from the server via lookup before approving.
    case deviceStarted(serverURL: String, userCode: String, matchCode: String)
    /// TV → phone, terminal per-server outcome. `serverURL` always echoes
    /// the pushed URL, even when the TV signed in at another address, so a
    /// phone that keys on it keeps working. `error` is a
    /// ``PairingFailureCode`` raw value on failure.
    case serverResult(serverURL: String, status: PairingServerStatus, error: String?)
    /// phone → TV, no more servers; finish.
    case done
    /// either direction, abort.
    case cancel(reason: String)
    case select
    case tvInbox(SyncLANInbox)
    case tvFingerprints([String])
    indirect case found(SyncLANHeader, PairingMessage)
}

enum PairingServerStatus: String, Codable, Equatable {
    case signedIn
    case failed
}

/// Why a pushed server failed on the TV. Carried in `serverResult.error`
/// so the phone can say what to fix. Older TVs send only `auth_failed`, and
/// an unknown code from a newer TV reads as that generic failure.
enum PairingFailureCode: String, Codable, Equatable, Sendable {
    /// Device authorization could not be started or completed; the legacy
    /// catch-all.
    case authFailed = "auth_failed"
    /// The phone's user declined the request, or the server refused it.
    case denied
    /// The device code expired before approval, or was already used.
    case expired
    /// The TV could not reach the pushed address, and no offered
    /// alternative worked or was accepted.
    case unreachable
    /// An address answered with a different deployment identity.
    case identityMismatch = "identity_mismatch"
    /// The server is v1-only, or no longer accepts this app version, so one
    /// of them must be updated first. Older phones read it as `auth_failed`.
    case updateRequired = "update_required"
    /// The server approved the sign-in but the TV could not save it (for
    /// example the keychain refused the write). Shown on this TV only:
    /// Android has no `save_failed` yet, so the wire carries `auth_failed`
    /// (see `wireValue`) until both platforms agree on the code.
    case saveFailed = "save_failed"
    /// The TV refused the push because it can't keep more sign-ins (a Roku
    /// at its storage budget). Older phones read it as `auth_failed`.
    case limitReached = "limit_reached"

    init(wire: String?) {
        self = wire.flatMap(PairingFailureCode.init(rawValue:)) ?? .authFailed
    }

    /// What a TV sends in `serverResult.error`: only the codes both
    /// platforms share (auth_failed, denied, expired, unreachable,
    /// identity_mismatch, update_required, limit_reached).
    var wireValue: String {
        switch self {
        case .saveFailed: return PairingFailureCode.authFailed.rawValue
        default: return rawValue
        }
    }
}

extension PairingMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, v, route, version, fingerprints, seq, ack, tvPlatform
        case tvName, tvDeviceId, state, supportedVersions
        case serverURL, serverName, serverIdentity, endpoints, accountName
        case userCode, matchCode
        case status, error
        case reason
    }

    private enum Kind: String, Codable {
        case hello, pushServer, deviceStarted, serverResult, done, cancel, select, tvInbox, tvFingerprints
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if case let .found(header, payload) = self {
            try header.encode(to: encoder)
            try payload.encodeBody(to: encoder)
        } else {
            try c.encode(PairingProtocol.version, forKey: .v)
            try encodeBody(to: encoder)
        }
    }

    private func encodeBody(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .hello(tvName, tvDeviceId, state, supportedVersions):
            try c.encode(Kind.hello, forKey: .type)
            try c.encode(tvName, forKey: .tvName)
            try c.encode(tvDeviceId, forKey: .tvDeviceId)
            try c.encode(state, forKey: .state)
            try c.encode(supportedVersions, forKey: .supportedVersions)
            if supportedVersions.contains(2) {
                try c.encode(1, forKey: .seq)
                try c.encode(0, forKey: .ack)
                try c.encode("tvos", forKey: .tvPlatform)
            }
        case .found: throw SyncFailure.malformed
        case .select:
            try c.encode(Kind.select, forKey: .type)
            try c.encode("found", forKey: .route)
            try c.encode(2, forKey: .version)
        case let .tvInbox(inbox):
            try c.encode(Kind.tvInbox, forKey: .type)
            try inbox.encode(to: encoder)
        case let .tvFingerprints(values):
            try c.encode(Kind.tvFingerprints, forKey: .type)
            try c.encode(values, forKey: .fingerprints)
        case let .pushServer(serverURL, serverName, serverIdentity, endpoints, accountName):
            try c.encode(Kind.pushServer, forKey: .type)
            try c.encode(serverURL, forKey: .serverURL)
            try c.encodeIfPresent(serverName, forKey: .serverName)
            try c.encodeIfPresent(serverIdentity, forKey: .serverIdentity)
            try c.encodeIfPresent(endpoints, forKey: .endpoints)
            try c.encodeIfPresent(accountName, forKey: .accountName)
        case let .deviceStarted(serverURL, userCode, matchCode):
            try c.encode(Kind.deviceStarted, forKey: .type)
            try c.encode(serverURL, forKey: .serverURL)
            try c.encode(userCode, forKey: .userCode)
            try c.encode(matchCode, forKey: .matchCode)
        case let .serverResult(serverURL, status, error):
            try c.encode(Kind.serverResult, forKey: .type)
            try c.encode(serverURL, forKey: .serverURL)
            try c.encode(status, forKey: .status)
            try c.encodeIfPresent(error, forKey: .error)
        case .done:
            try c.encode(Kind.done, forKey: .type)
        case let .cancel(reason):
            try c.encode(Kind.cancel, forKey: .type)
            try c.encode(reason, forKey: .reason)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .type)
        let version = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        switch kind {
        case .select:
            guard version == 2, try c.decode(String.self, forKey: .route) == "found",
                  try c.decode(Int.self, forKey: .version) == 2 else { throw SyncFailure.malformed }
            self = .select
        case .tvInbox:
            guard version == 2 else { throw SyncFailure.malformed }
            self = .tvInbox(try SyncLANInbox(from: decoder))
        case .tvFingerprints:
            guard version == 2 else { throw SyncFailure.malformed }
            self = .tvFingerprints(try c.decode([String].self, forKey: .fingerprints))
        case .hello:
            guard version == 1,
                  try c.decodeIfPresent(Int.self, forKey: .seq) ?? 1 == 1,
                  try c.decodeIfPresent(Int.self, forKey: .ack) ?? 0 == 0 else { throw SyncFailure.malformed }
            self = .hello(
                tvName: try c.decode(String.self, forKey: .tvName),
                tvDeviceId: try c.decode(String.self, forKey: .tvDeviceId),
                state: try c.decode(PairingReceiverState.self, forKey: .state),
                supportedVersions: try c.decode([Int].self, forKey: .supportedVersions)
            )
        case .pushServer:
            self = .pushServer(
                serverURL: try c.decode(String.self, forKey: .serverURL),
                serverName: try c.decodeIfPresent(String.self, forKey: .serverName),
                serverIdentity: try c.decodeIfPresent(String.self, forKey: .serverIdentity),
                endpoints: try c.decodeIfPresent([ServerEndpoint].self, forKey: .endpoints),
                accountName: try c.decodeIfPresent(String.self, forKey: .accountName)
            )
        case .deviceStarted:
            self = .deviceStarted(
                serverURL: try c.decode(String.self, forKey: .serverURL),
                userCode: try c.decode(String.self, forKey: .userCode),
                matchCode: try c.decode(String.self, forKey: .matchCode)
            )
        case .serverResult:
            self = .serverResult(
                serverURL: try c.decode(String.self, forKey: .serverURL),
                status: try c.decode(PairingServerStatus.self, forKey: .status),
                error: try c.decodeIfPresent(String.self, forKey: .error)
            )
        case .done:
            self = .done
        case .cancel:
            self = .cancel(reason: try c.decode(String.self, forKey: .reason))
        }
        if version == 2 {
            var header = try SyncLANHeader(from: decoder)
            // The envelope and payload share one JSON object. Only a push
            // proposes a store. In tvInbox the payload owns this same key.
            if kind != .pushServer { header.storeURL = nil }
            self = .found(header, self)
        } else if version != 1 { throw SyncFailure.unsupported }
    }
}
