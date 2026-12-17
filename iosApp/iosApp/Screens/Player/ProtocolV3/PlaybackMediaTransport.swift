import Foundation

/// The path a start or replan asks the server to carry its media on
/// (`media_transport`, `docs/playback-api.md` in silo-server). A request that
/// names none plans as regular.
enum PlaybackMediaTransport: String, Codable, Sendable, Equatable {
    case regular
    case direct
}

/// What a start or replan says about its transport, decided when its body is
/// encoded.
enum PlaybackTransportAdvice: Equatable, Sendable {
    /// Name no transport. The server is not known to take the member, and it
    /// refuses a body with a member it does not know.
    case unspecified
    case transport(PlaybackMediaTransport)
    /// The device is set to Direct only and has neither a Direct path nor a
    /// Local route: send nothing, say Direct is unavailable, and offer the
    /// switch to Automatic.
    case stop

    /// The member's value, or nil when the body names none.
    var mediaTransport: PlaybackMediaTransport? {
        if case .transport(let transport) = self { return transport }
        return nil
    }
}

/// How a start or replan gets its transport.
enum PlaybackTransportChoice: Equatable, Sendable {
    /// Ask the Direct connections client now. For a start, and for a replan
    /// the viewer asked for (a track, a quality or an output).
    case advised
    /// Send this one where the server takes the member. For playback that
    /// never takes the direct path: an audiobook, a Watch Party, a receiver.
    case fixed(PlaybackMediaTransport)
    /// A replan the app starts itself for the plan `planID`: a recovery, a
    /// seek, a quality step. It names the transport an action of the client
    /// asks for that plan, and `current`, the plan's own, when none does.
    case recovery(planID: String, current: PlaybackMediaTransport)
}

/// What the Direct connections client asks of the player that holds a plan
/// (contract v1, step 8).
enum PlaybackPlanAction: Equatable, Sendable {
    /// The direct path no longer carries the plan. Replan as after a network
    /// failure; the request names the transport the action gives.
    case replan
    /// The device is set to Direct only and the direct path ended: stop, and
    /// say that Direct is unavailable.
    case stop
    /// The gateway moved while the app was in the background, and the plan's
    /// URLs are dead: open the plan again and load the URLs that returns.
    case reopen
}

/// How one opened plan's media is fetched.
struct PlaybackPlanRoute: Sendable, Equatable {
    /// Names this open to ``DirectConnections``.
    let id: UUID
    let planID: String
    /// The plan's media URLs are the Direct gateway's loopback URLs. They
    /// take no credential and no app header, and never go to a receiver.
    let usesGateway: Bool
    /// The plan's own transport, for the path label.
    let mediaTransport: PlaybackMediaTransport
    /// Fetch a regular plan over HTTP/1.1 where the stack can. Apple's
    /// stacks cannot pin a protocol, so this is advice.
    let requiresHTTP11: Bool
    /// The tokens in the plan's gateway URLs, which the logs must not show
    /// (``PlaybackGatewayURL/tokens(inPlan:)``).
    var gatewayTokens: [String] = []
}

/// A plan the Direct connections client opened: the plan JSON to play, with
/// its URLs already rewritten for the route.
struct OpenedPlaybackPlan: Sendable {
    let plan: Data
    let route: PlaybackPlanRoute
}

/// The plan could not be opened on the direct path. The client has listed
/// what to do about it (a replan on the regular path, or a stop on a
/// Direct-only device).
struct PlaybackPlanNotRunnable: Error, Equatable {}

/// A Direct-only device cannot play now: no Direct path and no Local route.
struct DirectOnlyUnavailable: Error, Equatable {}

/// The Direct connections client for the account closed, as at sign-out.
struct DirectConnectionsClosed: Error, Equatable {}
