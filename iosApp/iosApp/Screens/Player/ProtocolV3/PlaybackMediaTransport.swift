import Foundation

/// The path a start or replan asks the server to carry its media on
/// (`media_transport`, `docs/playback-api.md` in silo-server). A request that
/// names none plans as regular.
enum PlaybackMediaTransport: String, Codable, Sendable, Equatable {
    case regular
    case direct
}

extension PlaybackMediaTransport {
    /// Whether a start or replan on `transport` carries a bandwidth estimate
    /// from `source`. An estimate that is not the session's own measurement
    /// is the regular path's stored reading, which says nothing about the
    /// direct path (contract v1, step 6).
    static func carriesEstimate(on transport: PlaybackMediaTransport?, source: String?) -> Bool {
        transport != .direct || source == PlaybackProtocolV3.BandwidthEstimateSource.observedRebuffer
    }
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
    /// Ask the Direct connections client now, for a start. On an Automatic
    /// device a start whose direct path is still coming up waits for it, a
    /// bounded time (``DirectConnectionsCoordinator/startPathWait``).
    case advised
    /// Ask the Direct connections client now and take its answer as it is,
    /// for a replan the viewer asked for (a track, a quality or an output).
    /// It moves the play onto the direct path when that is up, and holds a
    /// playing stream for no path that is not.
    case advisedNow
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
/// The player says so and offers the switch to Automatic.
struct DirectOnlyUnavailable: LocalizedError, Equatable {
    var errorDescription: String? { AppLanguage.string(.playerErrorDirectUnavailable) }

    /// Whether `error` ends playback because the device is set to Direct
    /// only: this error, or, on such a device, the server's answer that no
    /// route satisfies its routing rules. The server gives that answer for
    /// rules the Connection path has no part in, so on an Automatic device
    /// it is an ordinary failure, which the switch would not change.
    static func isCause(of error: Error, onDirectOnlyDevice: Bool) -> Bool {
        error is DirectOnlyUnavailable
            || (onDirectOnlyDevice && (error as? PlaybackV3TerminalFailure)?.reason == "routing_policy_unsatisfied")
    }
}

extension PlaybackTransportChoice {
    /// Playback that never takes the direct path. Its transport does not
    /// turn on what the Direct connections client advises.
    var isFixed: Bool {
        if case .fixed = self { true } else { false }
    }

    /// The transport a start, or a replan the viewer asked for, may take. A
    /// Watch Party's media stays on the regular path. So does media that an
    /// AirPlay receiver may take over: the receiver fetches it itself and
    /// cannot reach the gateway. A Direct-only device has no regular path to
    /// give the receiver, so it keeps the advice and plays on the device.
    static func forStart(watchParty: Bool, airPlayRoute: Bool, directOnly: Bool) -> Self {
        watchParty || (airPlayRoute && !directOnly) ? .fixed(.regular) : .advised
    }

    /// The transport of a replan. One the viewer asked for (a track, a
    /// quality, an output) reads it afresh, as the `start` does, without the
    /// start's wait for a path (``advisedNow``). One the app starts itself
    /// gets nil and keeps the transport of the plan it replaces
    /// (``recovery(planID:current:)``). A Watch Party's names the regular
    /// path outright: a recovery on a Direct-only device asks for the direct
    /// path, and a party's media never takes it.
    static func forReplan(viewerAsked: Bool, watchParty: Bool, start: Self) -> Self? {
        if viewerAsked { return start == .advised ? .advisedNow : start }
        return watchParty ? .fixed(.regular) : nil
    }
}

/// How a playing plan's media travels, for the playback stats (contract v1,
/// step 11): from the plan's own route, never from what the client could
/// reach now.
enum PlaybackConnectionPathLabel: Equatable, Sendable {
    case direct
    case local
    case regular

    /// The label of a plan with `route`, whose media `usesLocalRoute`.
    init(route: PlaybackPlanRoute, usesLocalRoute: Bool) {
        if route.mediaTransport == .direct {
            self = .direct
        } else {
            self = usesLocalRoute ? .local : .regular
        }
    }

    var text: LocalizedStringResource {
        switch self {
        case .direct: .playerStatsConnectionPathDirect
        case .local: .playerStatsConnectionPathLocal
        case .regular: .playerStatsConnectionPathRegular
        }
    }
}

/// The Direct connections client for the account closed, as at sign-out.
struct DirectConnectionsClosed: Error, Equatable {}
