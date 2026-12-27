import Foundation

/// `POST /api/v2/playback/start`. The server refuses unknown members, so the
/// body is exactly the v3 start plus `installation_id`, with `file_id` as the
/// opaque string the v2 schema declares.
struct APIv2PlaybackStartBody: Encodable {
    let installationId: String
    let protocolVersion: Int
    let clientFeatures: [String]
    let fileId: String
    let profileId: String
    let playbackAttemptId: String
    let qualityPreference: String
    let subtitleFidelityPreference: String
    let progressPersistence: String?
    let startPosition: Double?
    let audioTrackId: String?
    let audioTrackIndex: Int?
    let subtitleTrackId: String?
    let subtitleTrackIndex: Int?
    let metered: Bool
    let bandwidthEstimateKbps: Int?
    let bandwidthCapKbps: Int?
    let clientCapabilities: PlaybackV3CodecCapabilities
    let clientPlaybackContext: PlaybackV3ClientContext
    let allowAlternateVersions: Bool?
    let watchPartyPreparation: WatchPartyPreparation?
    let bandwidthEstimateSource: String?
    let learnedLimit: String?
    let origin: String?
    let mediaTransport: String?

    init(_ request: PlaybackV3StartRequest, installationID: String) {
        installationId = installationID
        protocolVersion = request.protocolVersion
        clientFeatures = request.clientFeatures
        fileId = String(request.fileId)
        profileId = request.profileId
        playbackAttemptId = request.playbackAttemptId
        qualityPreference = request.qualityPreference
        subtitleFidelityPreference = request.subtitleFidelityPreference
        progressPersistence = request.progressPersistence
        startPosition = request.startPosition
        audioTrackId = request.audioTrackId
        audioTrackIndex = request.audioTrackIndex
        subtitleTrackId = request.subtitleTrackId
        subtitleTrackIndex = request.subtitleTrackIndex
        metered = request.metered
        bandwidthEstimateKbps = request.bandwidthEstimateKbps
        bandwidthCapKbps = request.bandwidthCapKbps
        clientCapabilities = request.clientCapabilities
        clientPlaybackContext = request.clientPlaybackContext
        allowAlternateVersions = request.allowAlternateVersions
        watchPartyPreparation = request.watchPartyPreparation
        mediaTransport = request.mediaTransport
        // Only the buffering-quality members the server accepts.
        let permitted = PlaybackV3BufferingQualityRequest.permittedMembers(
            clientFeatures: request.clientFeatures,
            bandwidthEstimateKbps: request.bandwidthEstimateKbps,
            bandwidthEstimateSource: request.bandwidthEstimateSource,
            learnedLimit: request.learnedLimit
        )
        bandwidthEstimateSource = permitted.bandwidthEstimateSource
        learnedLimit = permitted.learnedLimit
        origin = request.origin
    }
}

struct APIv2PlaybackSource: Decodable {
    let mediaFileId: String
    let durationSeconds: Double?
    let container: String?
    let videoCodec: String?
    let videoProfile: String?
    let videoLevel: Int?
    let bitDepth: Int?
    let colorRange: String?
    let width: Int?
    let height: Int?
    let frameRate: Double?
    let bitrateKbps: Int?
    let dynamicRange: String?
    let hdr10Plus: Bool
    let dolbyVisionProfile: Int?
    let dvBlCompatId: Int?
    let dvEnhancementLayer: String
    let audioCodec: String?
    let audioChannels: Int?
    let audioLayout: String?
    let videoCopyUnsafe: Bool?

    func legacy() throws -> PlaybackV3SourceDescriptor {
        PlaybackV3SourceDescriptor(
            mediaFileId: try APIv2PlaybackID.legacy(mediaFileId),
            durationSeconds: durationSeconds,
            container: container,
            videoCodec: videoCodec,
            videoProfile: videoProfile,
            videoLevel: videoLevel,
            bitDepth: bitDepth,
            colorRange: colorRange,
            width: width,
            height: height,
            frameRate: frameRate,
            bitrateKbps: bitrateKbps,
            dynamicRange: dynamicRange,
            hdr10Plus: hdr10Plus,
            dolbyVisionProfile: dolbyVisionProfile,
            dvBlCompatId: dvBlCompatId,
            dvEnhancementLayer: dvEnhancementLayer,
            audioCodec: audioCodec,
            audioChannels: audioChannels,
            audioLayout: audioLayout,
            videoCopyUnsafe: videoCopyUnsafe)
    }
}

struct APIv2PlaybackPlan: Decodable {
    let protocolVersion: Int
    let planId: String
    let sessionId: String?
    let expiresAt: String?
    let delivery: String
    let planAttemptKey: String
    let stream: PlaybackV3Stream
    let timeline: PlaybackV3Timeline
    let selectedTracks: PlaybackV3SelectedTracks
    let effectiveRecipe: PlaybackV3EffectiveRecipe
    let claims: PlaybackV3ValidationClaims
    let subtitle: PlaybackV3SubtitleDecision
    let transformations: [PlaybackV3Transformation]
    let appliedQuirks: [PlaybackV3AppliedQuirk]
    let runtimeCorrections: [String]
    let degradationWarnings: [PlaybackV3DegradationWarning]
    let decisionReason: String
    let requestedMediaFileId: String
    let effectiveMediaFileId: String
    let source: APIv2PlaybackSource
    let subtitleFidelityPolicy: String
    let availableQualities: [PlaybackV3AvailableQuality]
    let bandwidthLimit: PlaybackV3BandwidthLimit?
    let activeQuality: String?
    let mediaTransport: String?

    func legacy() throws -> PlaybackV3Plan {
        PlaybackV3Plan(
            protocolVersion: protocolVersion,
            planId: planId,
            sessionId: sessionId,
            expiresAt: expiresAt,
            delivery: delivery,
            planAttemptKey: planAttemptKey,
            stream: stream,
            timeline: timeline,
            selectedTracks: selectedTracks,
            effectiveRecipe: effectiveRecipe,
            claims: claims,
            subtitle: subtitle,
            transformations: transformations,
            appliedQuirks: appliedQuirks,
            runtimeCorrections: runtimeCorrections,
            degradationWarnings: degradationWarnings,
            decisionReason: decisionReason,
            requestedMediaFileId: try APIv2PlaybackID.legacy(requestedMediaFileId),
            effectiveMediaFileId: try APIv2PlaybackID.legacy(effectiveMediaFileId),
            source: try source.legacy(),
            subtitleFidelityPolicy: subtitleFidelityPolicy,
            availableQualities: availableQualities,
            bandwidthLimit: bandwidthLimit,
            activeQuality: activeQuality,
            mediaTransport: mediaTransport)
    }
}

struct APIv2PlaybackDecision: Decodable {
    let protocolVersion: Int?
    let serverFeatures: [String]
    let outcome: String?
    let sessionId: String?
    let playbackPlan: APIv2PlaybackPlan?
    let terminal: PlaybackV3Terminal?

    /// The player's decision shape.
    func legacy() throws -> PlaybackV3DecisionResponse {
        PlaybackV3DecisionResponse(
            protocolVersion: protocolVersion,
            serverFeatures: serverFeatures,
            outcome: outcome,
            sessionId: sessionId,
            playbackPlan: try playbackPlan?.legacy(),
            terminal: terminal)
    }
}

/// The current player owns integer file handles. Keep the wire opaque and
/// refuse an unrepresentable handle rather than truncating or rounding it.
private enum APIv2PlaybackID {
    static func legacy(_ value: String) throws -> Int {
        guard let id = Int(value), id > 0, String(id) == value else { throw PlaybackSequencedError.invalidResponse }
        return id
    }
}

/// `GET /api/v2/playback/capabilities`. `installation_id` is optional in the
/// schema, but every playback mutation requires it, so an available document
/// without one cannot start playback.
struct APIv2PlaybackCapabilities: Decodable {
    let installationId: String?
    let revision: String
    let state: String
    let allowed: Bool
    let protocolVersions: [Int]
    let features: [String]
    /// With `connection_speed_v1`: the bandwidth probe on the path this
    /// client's media takes, on the origin the request arrived on.
    let bandwidthProbeUrl: String?
    /// The rate a quick speed test has to prove; absent when the server has
    /// no target.
    let bandwidthProbeTargetKbps: Int?
    /// False when the admin turned automatic speed tests off.
    let bandwidthProbeAutomatic: Bool?
    /// How long a speed reading stays current.
    let bandwidthProbeMaxAgeSeconds: Int?

    static var notConfigured: PlaybackV3TerminalFailure {
        appFailure(reason: "playback_not_configured", .errorsApplePlaybackNotConfigured)
    }

    /// A refusal this app words itself: English for the server and the logs,
    /// the app's language on screen.
    private static func appFailure(reason: String, _ text: LocalizedStringResource) -> PlaybackV3TerminalFailure {
        PlaybackV3TerminalFailure(reason: reason,
            message: AppLanguage.inEnglish { AppLanguage.string(text) }, retryable: false,
            displayMessage: AppLanguage.string(text))
    }

    /// The installation id every mutation must echo, once the server offers
    /// the whole contract this client plays through: protocol 3, the neutral
    /// plan, header-authenticated media and sequenced progress.
    func requireAvailable() throws -> String {
        if state == "not_configured" { throw Self.notConfigured }
        if state == "unsupported" {
            throw PlaybackV3TerminalFailure(reason: "playback_unsupported",
                message: "This server does not support API v2 playback. Update the server to start watching.",
                retryable: false, displayMessage: UpdateRequirement.serverMessage)
        }
        guard state == "available", allowed else {
            throw Self.appFailure(reason: "playback_unavailable", .errorsApplePlaybackNotAvailableForProfile)
        }
        let required = [PlaybackProtocolV3.planFeature, PlaybackProtocolV3.neutralContractFeature,
                        PlaybackProtocolV3.headerAuthenticatedMediaFeature, PlaybackSequencedContract.feature]
        guard protocolVersions.contains(PlaybackProtocolV3.version), required.allSatisfy(features.contains) else {
            throw PlaybackV3TerminalFailure(reason: "server_upgrade_required",
                message: AppLanguage.inEnglish { UpdateRequirement.serverMessage }, retryable: false,
                displayMessage: UpdateRequirement.serverMessage)
        }
        guard let installationId, !installationId.isEmpty else { throw Self.notConfigured }
        return installationId
    }
}

/// `GET /api/v2/playback/connection`: what the server knows about the calling
/// device on the connection it is using now. Served when the capability
/// document advertises `buffering_quality_v1`. Only `connection` is required:
/// `learned_limit` is null when there is none, and `probe` and
/// `auto_budget_kbps` arrive in a later phase, so a missing or malformed
/// optional member reads as absent instead of failing the whole answer.
struct APIv2PlaybackConnection: Decodable, Equatable, Sendable {
    /// The Auto limit learned from repeated rebuffering. It lasts seven days
    /// from `observedAt`, the most recent lowering.
    struct LearnedLimit: Decodable, Equatable, Sendable {
        let kbps: Int
        let observedAt: Date
        let expiresAt: Date
    }

    struct Probe: Decodable, Equatable, Sendable {
        let kbps: Int
        let measuredAt: Date
        /// `wifi`, `ethernet`, `cellular` or `other`.
        let transport: String
        /// The link is at least this fast: a quick test that reached its
        /// target, or a result over the probe's ceiling. Absent means false.
        let lowerBound: Bool

        private enum CodingKeys: String, CodingKey { case kbps, measuredAt, transport, lowerBound }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            kbps = try container.decode(Int.self, forKey: .kbps)
            measuredAt = try container.decode(Date.self, forKey: .measuredAt)
            transport = try container.decode(String.self, forKey: .transport)
            lowerBound = (try? container.decodeIfPresent(Bool.self, forKey: .lowerBound)) ?? false
        }
    }

    /// The throughput a plan's media requests received, kept as a lower
    /// bound on the link.
    struct PlaybackSample: Decodable, Equatable, Sendable {
        let kbps: Int
        let measuredAt: Date
    }

    /// `local`, `remote`, or `provider:<name>`.
    let connection: String
    let learnedLimit: LearnedLimit?
    let probe: Probe?
    let playbackSample: PlaybackSample?
    /// Computed by the server; clients display it and never compute it.
    let autoBudgetKbps: Int?
    /// Earliest timestamp for an automatic recovery quick probe while constrained.
    let retestAfter: Date?

    private enum CodingKeys: String, CodingKey {
        case connection, learnedLimit, probe, playbackSample, autoBudgetKbps, retestAfter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connection = try container.decode(String.self, forKey: .connection)
        learnedLimit = try? container.decodeIfPresent(LearnedLimit.self, forKey: .learnedLimit)
        probe = try? container.decodeIfPresent(Probe.self, forKey: .probe)
        playbackSample = try? container.decodeIfPresent(PlaybackSample.self, forKey: .playbackSample)
        autoBudgetKbps = try? container.decodeIfPresent(Int.self, forKey: .autoBudgetKbps)
        retestAfter = try? container.decodeIfPresent(Date.self, forKey: .retestAfter)
    }
}

/// `POST /api/v2/playback/bandwidth-probe/results`: one probe measurement,
/// which the server keeps as the latest for this device and connection.
struct APIv2PlaybackBandwidthProbeResult: Encodable, Equatable, Sendable {
    let kbps: Int
    let bytes: Int
    let durationMs: Int
    /// `wifi`, `ethernet`, `cellular` or `other`.
    let transport: String
    /// The link is at least `kbps`. Sent only when true: `false` is the
    /// default, and a server from before the speed-test redesign refuses
    /// the member.
    let lowerBound: Bool?
    /// The viewer started this test with **Test speed**; never set for the
    /// automatic quick test. A manual result above the stored learned limit
    /// clears it. Sent only when true, like `lower_bound`.
    let manual: Bool?
    /// The `Silo-Connection-Receipt` the probe's bytes came with, so the
    /// server files the result under the connection that carried them. A
    /// device that holds a Direct connections enrollment must return it.
    /// Sent only when the probe gave one: a server that sends none may not
    /// know the member.
    let connectionReceipt: String?

    init(kbps: Int, bytes: Int, durationMs: Int, transport: String, lowerBound: Bool, manual: Bool = false,
         connectionReceipt: String? = nil) {
        self.kbps = kbps
        self.bytes = bytes
        self.durationMs = durationMs
        self.transport = transport
        self.lowerBound = lowerBound ? true : nil
        self.manual = manual ? true : nil
        self.connectionReceipt = connectionReceipt
    }
}

/// Delegated credential for one owner-bound control handshake; never persisted.
struct APIv2PlaybackControlTicket: Decodable {
    let ticket: String
    let expiresIn: Int
    let maxConnectionSeconds: Int
    let `protocol`: String

    /// The longest connection lifetime accepted from a ticket. The server
    /// sends four hours; anything past a day is a misbehaving server or proxy.
    static let maxAcceptedConnectionSeconds = 86_400

    /// The upgrade request for this ticket. The ticket travels only in the
    /// `Sec-WebSocket-Protocol` header, never as a bearer token or in the URL.
    /// A plain-`http` server gets a `ws` upgrade: the ticket works for one
    /// handshake and expires within seconds, while every other request to that
    /// server already carries the full bearer token in cleartext.
    func handshake(serverURL: String, sessionID: String) throws -> APIv2PlaybackControlHandshake {
        let safeTicket = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard `protocol` == "silo.playback-control.v2", expiresIn > 0,
              (1...Self.maxAcceptedConnectionSeconds).contains(maxConnectionSeconds),
              !ticket.isEmpty, ticket.unicodeScalars.allSatisfy(safeTicket.contains),
              UUID(uuidString: sessionID) != nil,
              var url = URLComponents(string: serverURL),
              ["http", "https"].contains(url.scheme), url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw PlaybackSequencedError.invalidResponse
        }
        url.scheme = url.scheme == "https" ? "wss" : "ws"
        url.percentEncodedPath = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .split(separator: "/").map { "/" + $0 }.joined()
            + "/api/v2/playback/sessions/\(sessionID)/control/ws"
        guard let resolved = url.url else { throw PlaybackSequencedError.invalidResponse }
        var request = URLRequest(url: resolved)
        request.setValue("\(`protocol`), silo.ticket.\(ticket)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        return APIv2PlaybackControlHandshake(request: request, maxConnectionSeconds: maxConnectionSeconds)
    }
}

/// One control socket connection: the ticketed upgrade request and the
/// longest the connection may stay open before it reconnects with a new
/// ticket.
struct APIv2PlaybackControlHandshake: Sendable {
    let request: URLRequest
    let maxConnectionSeconds: Int
}

/// `GET /api/v2/playback/sessions/control/capabilities`. The server sends
/// an empty `protocol` while the handshake is not served.
struct APIv2PlaybackControlCapabilities: Decodable {
    let available: Bool
    let `protocol`: String
    let revision: String
    let state: String
    let allowed: Bool

    /// Whether this owner may mint a ticket for the v2 control handshake.
    var servesControlHandshake: Bool {
        allowed && state == "available" && available && `protocol` == "silo.playback-control.v2"
    }
}

struct APIv2PlaybackReplanBody: Encodable {
    let installationID: String
    let request: PlaybackV3ReplanRequest
    private enum CodingKeys: String, CodingKey { case installationID = "installation_id" }
    func encode(to encoder: Encoder) throws {
        try request.withPermittedBufferingQualityMembers.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(installationID, forKey: .installationID)
    }
}

struct APIv2PlaybackRouteEventBody: Encodable {
    let installationID: String
    let eventID: String
    let event: PlaybackV3RouteEvent
    private enum CodingKeys: String, CodingKey { case installationID = "installation_id", eventID = "event_id" }
    func encode(to encoder: Encoder) throws {
        try event.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(installationID, forKey: .installationID)
        try values.encode(eventID, forKey: .eventID)
    }
}

struct APIv2PlaybackRouteEventReceipt: Decodable {
    let eventId: String
    let outcome: String
}

/// `POST /api/v2/playback/{session_id}/progress`: one sequenced sample.
struct APIv2PlaybackProgressBody: Encodable {
    let installationID: String
    let sample: PlaybackSequencedSample
    private enum CodingKeys: String, CodingKey { case installationID = "installation_id" }
    func encode(to encoder: Encoder) throws {
        try sample.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(installationID, forKey: .installationID)
    }
}

/// `DELETE /api/v2/playback/{session_id}`. The optional final sample rides on
/// the stop, so `sequence` and `position` are sent together or not at all.
struct APIv2PlaybackStopBody: Encodable {
    let installationID: String
    let stopID: String
    let finalSample: PlaybackSequencedSample?
    private enum CodingKeys: String, CodingKey { case installationID = "installation_id", stopID = "stop_id" }
    func encode(to encoder: Encoder) throws {
        try finalSample?.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(installationID, forKey: .installationID)
        try values.encode(stopID, forKey: .stopID)
    }
}

/// The receipt for a progress or stop mutation. `accepted` is the latest
/// sample the server committed for the attempt, when there is one.
struct APIv2PlaybackMutation: Decodable, Equatable {
    struct Accepted: Decodable, Equatable {
        let sequence: Int64
        let position: Double
        let isPaused: Bool
    }

    let outcome: String
    let accepted: Accepted?
    let stopId: String?

    /// Progress: a newer or equal-and-identical sample was recorded, or the
    /// server already holds a newer one. Stop: this request's stop won, or an
    /// earlier stop (another client's, or the server's own expiry) did.
    enum Outcome {
        static let applied = "applied"
        static let replayed = "replayed"
        static let staleSample = "stale_sample"
        static let stopped = "stopped"
    }
}
