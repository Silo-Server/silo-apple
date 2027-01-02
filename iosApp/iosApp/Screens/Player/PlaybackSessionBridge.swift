import Foundation
import OSLog
import Synchronization
#if os(tvOS)
import TVServices
#endif

struct PreparedPlayback {
    let watchDetail: WatchDetail
    let selectedVersion: FileVersion
    let session: PlaybackSessionResponse
    let activeQualityId: String
    let protocolV3: PreparedPlaybackV3?

    init(
        watchDetail: WatchDetail,
        selectedVersion: FileVersion,
        session: PlaybackSessionResponse,
        activeQualityId: String = ApplePlaybackQuality.autoId,
        protocolV3: PreparedPlaybackV3? = nil
    ) {
        self.watchDetail = watchDetail
        self.selectedVersion = selectedVersion
        self.session = session
        self.activeQualityId = activeQualityId
        self.protocolV3 = protocolV3
    }

    /// "Series • S01E02 • Title", or "Series • Nov 20, 2026 • Title" when the
    /// watch detail says the series labels episodes by date.
    var displayTitle: String {
        if watchDetail.type == "episode" {
            let episodeTag = Self.episodeTag(
                season: watchDetail.seasonNumber, episode: watchDetail.episodeNumber,
                style: .tag, labels: watchDetail.episodeLabels, airDate: watchDetail.airDate
            ) ?? ""

            if let seriesTitle = watchDetail.seriesTitle, !seriesTitle.isEmpty, !episodeTag.isEmpty {
                return "\(seriesTitle) • \(episodeTag) • \(watchDetail.title)"
            }
        }

        return watchDetail.title
    }

    /// "S1 · E2" (or the air date for a date-labeled series), "S1" or "E2".
    static func episodeTag(
        season: Int?, episode: Int?, style: EpisodeLabel.Style, labels: String?, airDate: String?
    ) -> String? {
        switch (season, episode) {
        case let (season?, episode?):
            return EpisodeLabel.text(season: season, episode: episode, style: style, labels: labels, airDate: airDate)
        case let (season?, nil):
            return AppLanguage.string(.calendarSeasonShort(LocaleFormat.codeNumber(season)))
        case let (nil, episode?):
            return AppLanguage.string(.calendarEpisodeShort(LocaleFormat.codeNumber(episode)))
        case (nil, nil):
            return nil
        }
    }

    /// Build the hero-strip metadata bundle for the tvOS overlay. Reads
    /// everything off the already-fetched `WatchDetail` + `FileVersion` so
    /// the overlay doesn't need a second API call — we only transform the
    /// shapes the server already gave us into display strings, including a
    /// date-labeled episode's air date in place of its numbers.
    func playerMetadata() -> PlayerMetadata {
        let isEpisode = watchDetail.type == "episode"
        let episodeTag: () -> String? = {
            guard isEpisode else { return nil }
            return Self.episodeTag(
                season: watchDetail.seasonNumber, episode: watchDetail.episodeNumber,
                style: .caption, labels: watchDetail.episodeLabels, airDate: watchDetail.airDate
            )
        }

        return PlayerMetadata(
            seriesTitle: isEpisode ? watchDetail.seriesTitle : nil,
            episodeTag: episodeTag(),
            remoteEpisodeTag: AppLanguage.inEnglish(episodeTag),
            primaryTitle: watchDetail.title,
            year: isEpisode ? nil : watchDetail.year,
            overview: watchDetail.overview,
            badges: PlayerMetadata.streamBadges(version: selectedVersion, audioCodec: nil)
        )
    }
}

/// Why the server ended a session for good. Either way the player leaves
/// instead of renewing; the reason picks the notice it shows.
enum PlaybackServerEndReason: Equatable, Sendable {
    /// An administrator stopped it: 410 `playback_session_ended` with
    /// reason `admin`.
    case administrator
    /// Playback made no progress for as long as the server allows: 410
    /// `playback_session_ended` with reason `no_progress`.
    case noProgress
    /// 410 `playback_session_ended` with no reason, or one this app doesn't
    /// know: the server ended it, and nothing says who or why.
    case unspecified
    /// It stayed paused longer than the server allows: 410
    /// `playback_session_paused_timeout`, sent only to an attempt that
    /// advertised `paused_timeout_v1`.
    case pausedTimeout
}

enum PlaybackProgressReportResult: Equatable {
    case success
    case missingSession
    /// The server ended the session for good; the player leaves instead of
    /// renewing.
    case sessionEnded(PlaybackServerEndReason)
    case transientFailure
}

struct PlaybackV3TerminalFailure: LocalizedError, Equatable {
    let reason: String
    /// English: reported to the server, logged and matched (D44).
    let message: String
    /// Whether starting playback again can help. False only when a fresh
    /// session would fail the same way: the server's terminal outcome says
    /// so, or the server or profile cannot play at all until it changes.
    let retryable: Bool
    /// The text the player shows, in the app's language, for a failure the
    /// app itself wrote. Nil for the server's own text, which shows as sent.
    var displayMessage: String? = nil

    var errorDescription: String? { displayMessage ?? message }
}

extension PlaybackV3TerminalFailure: CustomStringConvertible {
    /// What logs print (`MediaLogRedactor.sanitize(error)`): the English
    /// fields only, as before `displayMessage` existed (D44).
    var description: String {
        "PlaybackV3TerminalFailure(reason: \(String(reflecting: reason)), message: \(String(reflecting: message)), retryable: \(retryable))"
    }
}

/// The server refused a subtitle switch: it has no route for the requested
/// track. Only the switch failed. The session and its current plan keep
/// playing, so the bridge reports no terminal and keeps its attempt state.
struct PlaybackV3SubtitleRefusal: LocalizedError, Equatable {
    let reason: String
    let message: String

    var errorDescription: String? { message }
}

/// Secondary metadata shown in the tvOS player overlay's hero strip.
/// Populated from the playback session at load time via
/// `PreparedPlayback.playerMetadata()` — everything here
/// is already fetched as part of `/api/v2/watch/{id}`, so no extra API
/// calls are needed. The player then keeps `badges` on the audio track and
/// the file that are playing.
struct PlayerMetadata: Equatable {
    /// For episodes: series title, e.g. "Foundation".
    var seriesTitle: String?
    /// For episodes: "S2 · E3" or similar compact tag.
    var episodeTag: String?
    /// The same tag in English, for the Remote Control state sent to the
    /// phone (D44: sent text stays English).
    var remoteEpisodeTag: String? = nil
    /// Episode display title when the container is a series episode.
    /// For movies, this is the only title and is shown as the hero title.
    var primaryTitle: String
    /// Release year for movies; nil for episodes.
    var year: Int?
    /// Short plot description. Surfaced as secondary text below the title.
    var overview: String?
    /// Tagged media attributes rendered as pills in the hero strip:
    /// "4K" / "HDR" / "DV" / "HEVC" / "5.1" etc.
    var badges: [String]

    static let empty = PlayerMetadata(
        seriesTitle: nil,
        episodeTag: nil,
        primaryTitle: "",
        year: nil,
        overview: nil,
        badges: []
    )

    /// The pills for `version`: resolution, HDR, video codec, then audio
    /// codec. `audioCodec` names the audio track that is playing; without it
    /// the file's own audio codec stands in.
    static func streamBadges(version: FileVersion, audioCodec: String?) -> [String] {
        var badges: [String] = []
        if let resolution = version.resolution, !resolution.isEmpty {
            badges.append(badgeLabel(forResolution: resolution))
        }
        if version.hdr == true {
            badges.append("HDR")
        }
        if let codec = version.codecVideo?.uppercased(), !codec.isEmpty {
            badges.append(codec)
        }
        if let audioCodec = audioCodec?.uppercased(), !audioCodec.isEmpty {
            badges.append(audioCodec)
        } else if let audioCodec = version.codecAudio?.uppercased(), !audioCodec.isEmpty {
            badges.append(audioCodec)
        }
        return badges
    }

    /// Map raw resolution strings ("1920x1080", "1080p", "2160p") to the
    /// short marketing label shown in the overlay ("4K" / "FHD" / "HD" / "SD").
    static func badgeLabel(forResolution raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("2160") || lower.contains("4k") { return "4K" }
        if lower.contains("1440") { return "QHD" }
        if lower.contains("1080") { return "FHD" }
        if lower.contains("720") { return "HD" }
        if lower.contains("480") { return "SD" }
        return raw.uppercased()
    }
}

enum PlaybackDeliveryStrategy {
    case direct
    case remux
    case transcode

    var name: String {
        switch self {
        case .direct:
            return "direct"
        case .remux:
            return "remux"
        case .transcode:
            return "transcode"
        }
    }
}

/// One capability probe per server, shared by video and audiobook playback.
/// It reads `GET /api/v2/playback/capabilities` and hands out the server's
/// `installation_id`, which every v2 playback mutation must echo. The
/// Aether-only client requires the neutral plan contract and credential-free,
/// header-authenticated media transport before it can expose a source URL to
/// the engine. Keeping the in-flight task in the cache prevents two player
/// models starting together from issuing duplicate probes.
actor PlaybackV3CapabilityGate {
    static let shared = PlaybackV3CapabilityGate()

    /// What the server advertises, as far as this client's contract cares.
    /// `authorizedMediaOrigins` is optional and only informs which feature
    /// tokens a start request may negotiate.
    struct NeutralProtocolV3Capability: Equatable, Sendable {
        /// The server's playback installation. It changes only when the
        /// server's database identity does; a mutation that carries a stale
        /// one is refused with 409 `installation_changed`.
        let installationID: String
        let authorizedMediaOrigins: Bool
        /// `buffering_quality_v1`: starts opt in, and the connection endpoints
        /// exist. Each decision's `server_features` says the same for replans.
        var bufferingQuality = false
        /// `connection_speed_v1`: the server serves a bandwidth probe on the
        /// media path, takes probe results, and reports the probe and the
        /// Auto budget on the connection endpoint.
        var connectionSpeed = false
        /// `hls_subtitle_renditions_all_v1`: an HLS plan may carry every
        /// embedded text track as a rendition of its stream.
        var subtitleRenditionsAll = false
    }

    private let tokenStore: TokenStore
    private let fetch: @Sendable (CapturedOrdinaryRequestAuth) async throws -> APIv2PlaybackCapabilities
    private var availabilityByServerId: [String: NeutralProtocolV3Capability] = [:]
    private var probeByServerId: [String: Task<NeutralProtocolV3Capability, Error>] = [:]

    init(
        tokenStore: TokenStore = .shared,
        fetch: @escaping @Sendable (CapturedOrdinaryRequestAuth) async throws -> APIv2PlaybackCapabilities = {
            try await SiloAPI.shared.apiV2Client.playbackCapabilities(auth: $0)
        }
    ) {
        self.tokenStore = tokenStore
        self.fetch = fetch
    }

    /// The active server's capability. `fresh` skips the cached one, for a
    /// surface that must follow a feature the server adds or withdraws while
    /// the app runs (Settings); a probe already on its way is fresh enough.
    @discardableResult
    func requireNeutralProtocolV3(fresh: Bool = false) async throws -> NeutralProtocolV3Capability {
        guard let auth = await tokenStore.captureOrdinaryRequestAuth() else {
            throw HTTPError.requestIdentityChanged
        }
        let serverId = auth.account.serverId
        if !fresh, let cached = availabilityByServerId[serverId] {
            return cached
        }
        let probe: Task<NeutralProtocolV3Capability, Error>
        if let pending = probeByServerId[serverId] {
            probe = pending
        } else {
            let fetch = fetch
            probe = Task {
                do {
                    let capabilities = try await fetch(auth)
                    return NeutralProtocolV3Capability(
                        installationID: try capabilities.requireAvailable(),
                        authorizedMediaOrigins: capabilities.features.contains(
                            PlaybackProtocolV3.authorizedMediaOriginsFeature
                        ),
                        bufferingQuality: capabilities.features.contains(PlaybackProtocolV3.bufferingQualityFeature),
                        connectionSpeed: capabilities.features.contains(PlaybackProtocolV3.connectionSpeedFeature),
                        subtitleRenditionsAll: capabilities.features.contains(
                            PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature
                        )
                    )
                } catch {
                    throw Self.terminalFailure(for: error)
                }
            }
            probeByServerId[serverId] = probe
        }
        do {
            let available = try await probe.value
            // A positive capability is stable until the server reports that
            // its installation changed. A refusal may only mean that a rolling
            // server upgrade or proxy repair has not reached this client yet,
            // so it is never cached and the next Play attempt probes again.
            availabilityByServerId[serverId] = available
            probeByServerId[serverId] = nil
            return available
        } catch {
            probeByServerId[serverId] = nil
            throw error
        }
    }

    /// Drops every cached capability that still names `stale`'s installation,
    /// so the next `requireNeutralProtocolV3()` probes again. A capability a
    /// concurrent caller already refreshed is left alone.
    func invalidate(_ stale: NeutralProtocolV3Capability) {
        availabilityByServerId = availabilityByServerId.filter { $0.value.installationID != stale.installationID }
    }

    /// Runs `start` with the current capability. When the server refuses it
    /// with 409 `installation_changed`, drops the cached capability, probes
    /// again and runs `start` once more with the fresh one. `start` must mint
    /// a new `playback_attempt_id` on every call: the refused attempt belongs
    /// to the old installation and is never reused.
    ///
    /// The probe is an unstructured task, so awaiting it does not observe the
    /// caller's cancellation. Each start therefore checks cancellation first:
    /// a start run for a player that is already gone would allocate a server
    /// session nobody owns.
    nonisolated func withInstallationRefresh<T>(
        _ start: (NeutralProtocolV3Capability) async throws -> T
    ) async throws -> T {
        let capability = try await requireNeutralProtocolV3()
        try Task.checkCancellation()
        do {
            return try await start(capability)
        } catch where Self.isInstallationChanged(error) {
            await invalidate(capability)
            let refreshed = try await requireNeutralProtocolV3()
            try Task.checkCancellation()
            return try await start(refreshed)
        }
    }

    static func isInstallationChanged(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.status == 409 && problem.identifier == "installation_changed"
    }

    /// Maps a failed probe onto the player's terminal failure. A v1-only
    /// server and a server with no playback installation identity cannot
    /// start playback until the server changes, so neither is retried.
    private static func terminalFailure(for error: Error) -> Error {
        switch error {
        case APIv2Error.serverUpdateRequired:
            return PlaybackV3TerminalFailure(reason: "server_upgrade_required",
                message: AppLanguage.inEnglish { UpdateRequirement.serverMessage }, retryable: false,
                displayMessage: UpdateRequirement.serverMessage)
        case APIv2Error.problem(let problem) where problem.status == 409 && problem.identifier == "capability_not_configured":
            return APIv2PlaybackCapabilities.notConfigured
        default:
            return error
        }
    }
}

/// Single-owner handoff for one cancellation-shielded request outcome.
///
/// Exactly one of the caller and the shielded request itself takes the result,
/// never both — otherwise a cancelled start could return a session *and* delete
/// it. A mutex rather than an actor because `withTaskCancellationHandler`'s
/// cancellation handler is synchronous and cannot `await`. Continuations are
/// resumed after the lock is released.
final class PlaybackCancellationShieldGate<Value>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, Error>?
        var bufferedOutcome: Result<Value, Error>?
        var callerSettled = false
    }

    private let state = Mutex(State())

    /// Suspends the caller until the outcome arrives, or resumes it immediately
    /// when the outcome (or a cancellation) already landed.
    func attachCaller(_ continuation: CheckedContinuation<Value, Error>) {
        let immediate: Result<Value, Error>? = state.withLock { locked in
            if let buffered = locked.bufferedOutcome {
                locked.bufferedOutcome = nil
                return buffered
            }
            if locked.callerSettled {
                return .failure(CancellationError())
            }
            locked.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    /// Returns `true` when the caller took the outcome, `false` when it gave up
    /// first and the shielded request now owns the cleanup.
    func deliver(_ outcome: Result<Value, Error>) -> Bool {
        let handoff: (delivered: Bool, waiting: CheckedContinuation<Value, Error>?) = state.withLock { locked in
            guard !locked.callerSettled else { return (false, nil) }
            locked.callerSettled = true
            guard let waiting = locked.continuation else {
                // The caller has not suspended yet; `attachCaller` collects this.
                locked.bufferedOutcome = outcome
                return (true, nil)
            }
            locked.continuation = nil
            return (true, waiting)
        }
        handoff.waiting?.resume(with: outcome)
        return handoff.delivered
    }

    /// The caller was cancelled. It stops waiting now; the request keeps going.
    func abandon() {
        let waiting: CheckedContinuation<Value, Error>? = state.withLock { locked in
            guard !locked.callerSettled else { return nil }
            locked.callerSettled = true
            let waiting = locked.continuation
            locked.continuation = nil
            return waiting
        }
        waiting?.resume(throwing: CancellationError())
    }
}

struct PlaybackCancellationShield<Value> {
    private let gate: PlaybackCancellationShieldGate<Value>
    /// Includes reclaiming a late allocation after the caller has gone away.
    let completion: Task<Void, Never>

    /// Runs a server-allocating request so caller-side cancellation cannot
    /// orphan what it allocated.
    ///
    /// `URLSession` aborts on task cancellation, and `POST /playback/start` has
    /// no idempotent retract: a request cancelled after it reached the server
    /// leaves a session nothing on the client will ever stop. So the request
    /// runs in an unstructured child that does not inherit cancellation — an
    /// `async let` or task-group child would inherit it and reintroduce exactly
    /// that abort. The caller still observes its own cancellation and throws
    /// promptly, because the autoplay start timeout has to fire on time; the
    /// child then reclaims the result the caller never saw.
    init(
        operation: @escaping @Sendable () async throws -> Value,
        reclaim: @escaping @Sendable (Value) async -> Void
    ) {
        let gate = PlaybackCancellationShieldGate<Value>()
        self.gate = gate
        completion = Task {
            let outcome: Result<Value, Error>
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            // Only the abandoned path reclaims, so there is one owner and no
            // duplicate retirement.
            guard !gate.deliver(outcome), case .success(let value) = outcome else { return }
            await reclaim(value)
        }
    }

    func value() async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.attachCaller(continuation)
            }
        } onCancel: {
            gate.abandon()
        }
    }
}

/// Owns the server playback-session lifecycle (start, progress reporting,
/// stop) and Protocol V3 contract state. Capability reporting must stay aligned
/// with what the active AetherEngine boundary can actually execute.
actor PlaybackSessionBridge {
    private static let nearEndResumeSuppressionSeconds: Double = 5
    private static let pastEndResumeClampSeconds: Double = 0.25

    nonisolated static func validateFixedSource(
        requestedFileId: Int?, availableFileIds: [Int], position: Double?
    ) throws {
        guard let requestedFileId, availableFileIds.contains(requestedFileId),
              let position, position.isFinite, position >= 0 else {
            throw fixedSourceFailure()
        }
    }

    /// The title no longer lists the file the channel's schedule names. The
    /// failure says so in its own words, so a diagnostics report does not read
    /// as a Watch Party's.
    nonisolated static func channelSourceFailure() -> PlaybackV3TerminalFailure {
        PlaybackV3TerminalFailure(
            reason: "channel_source_unavailable",
            message: "The channel's scheduled media file is unavailable.", // i18n-ignore: English data: logged or sent to the server (D44)
            retryable: false
        )
    }

    /// What a channel start sends together. The server refuses `origin: "tv"`
    /// without client-held progress. A library start sends none of it.
    nonisolated static func channelStartFields(
        _ liveChannel: LiveChannelStart?, startPosition: Double?, now: Date
    ) -> (origin: String?, progressPersistence: String?, startPosition: Double?) {
        guard let liveChannel else { return (nil, nil, startPosition) }
        return ("tv", "client", liveChannel.startPosition(requested: startPosition, at: now))
    }

    /// The failure for a refused plan. A channel whose title is only there in
    /// 4K says so; any other reason shows as for a library title.
    nonisolated static func terminalFailure(
        _ terminal: PlaybackV3Terminal, onChannel: Bool, versions: [FileVersion]
    ) -> PlaybackV3TerminalFailure {
        let only4K = onChannel && terminal.reason == "no_alternate_version" && DetailVersionSelection.isOnly4K(versions)
        return PlaybackV3TerminalFailure(
            reason: terminal.reason,
            message: terminal.message,
            retryable: terminal.retryable,
            displayMessage: only4K ? AppLanguage.string(.tvPlayerStartFailedOnly4K) : nil
        )
    }

    nonisolated static func fixedSourceFailure() -> PlaybackV3TerminalFailure {
        PlaybackV3TerminalFailure(
            reason: "room_source_unavailable",
            message: "The Watch Party's selected media version is unavailable.", // i18n-ignore: English data: logged or sent to the server (D44)
            retryable: false,
            displayMessage: AppLanguage.string(.watchPartyPlayerVersionUnavailable)
        )
    }

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "Playback"
    )

    private var sessionId: String?
    private var currentSession: PlaybackSessionResponse?
    /// The owner and installation of the newest adopted start. Stale sessions
    /// of this player are retired under it as well: the owner cannot change
    /// under a live player, and the server compares the installation with its
    /// current one, so the newest is the one it accepts.
    private var authority: PlaybackV2SessionAuthority?
    /// Sequences every progress sample, including the final one a stop
    /// carries, per server session.
    private var progressSequence = PlaybackProgressSequence()

    private struct ActiveProtocolV3 {
        let playbackAttemptId: String
        var planAttemptId: String
        var planAttemptKey: String
        var attemptedPlanKeys: [String]
        var attemptCount: Int
        var clientQualityId: String
        /// True after the user selects an exact quality identifier advertised
        /// by the active plan. Recovery replans must keep that identifier
        /// instead of translating it through the local Settings ladder.
        var usesServerQualityPreference: Bool
        /// The independent bandwidth ceiling captured for this attempt. Every
        /// replan must repeat it or recovery silently widens the connection.
        var bandwidthCapKbps: Int?
        var snapshot: ApplePlaybackV3CapabilitySnapshot
        var serverFeatures: [String]
        /// Attempt-sticky: the server silently restores the negotiated origin
        /// state on a replan, so every replan repeats what the start request
        /// negotiated. Changing it means a new attempt, not a replan.
        let negotiatedAuthorizedMediaOrigins: Bool
        /// Attempt-sticky like the origin state.
        let negotiatedSubtitleRenditionsAll: Bool
        let fixedMediaFileId: Int?
        let onChannel: Bool
        var plan: PlaybackV3Plan
        /// How the Direct connections client routes `plan`; nil when the
        /// account has no such client and the plan plays as it came.
        var route: PlaybackPlanRoute?
        /// `plan` as the server sent it, kept while it is open: a plan whose
        /// gateway moved is opened again from these bytes.
        var rawPlan: Data?
    }

    /// Takes over the quality pair of a new connection without a replan,
    /// because the original that `planId` plays fits it. Later replans of the
    /// session, such as a track change, then ask within the new limits.
    func adoptQualityAxes(_ axes: AppleQualityAxes, forPlan planId: String) {
        guard activeProtocolV3?.plan.planId == planId else { return }
        let selection = ApplePlaybackQuality.protocolV3Selection(axes: axes)
        activeProtocolV3?.clientQualityId = selection.clientQualityId
        activeProtocolV3?.usesServerQualityPreference = selection.isServerOwned
        activeProtocolV3?.bandwidthCapKbps = selection.bandwidthCapKbps
    }

    private struct ProtocolV3AttemptIdentity: Equatable {
        let playbackAttemptId: String
        let planAttemptId: String
        let planAttemptKey: String

        init(_ active: ActiveProtocolV3) {
            playbackAttemptId = active.playbackAttemptId
            planAttemptId = active.planAttemptId
            planAttemptKey = active.planAttemptKey
        }
    }

    private struct StagedProtocolV3Start {
        let playbackAttemptId: String
        let clientQualityId: String
        let bandwidthCapKbps: Int?
        let snapshot: ApplePlaybackV3CapabilitySnapshot
        let serverFeatures: [String]
        let negotiatedAuthorizedMediaOrigins: Bool
        let negotiatedSubtitleRenditionsAll: Bool
        let fixedMediaFileId: Int?
        let onChannel: Bool
        let plan: PlaybackV3Plan
        let route: PlaybackPlanRoute?
        let rawPlan: Data?
        /// The transport the start named.
        let requestedTransport: PlaybackMediaTransport?
        /// See ``PreparedPlaybackV3/directPlanNotRunnable``.
        let directPlanNotRunnable: Bool
        let sessionId: String
        let selectedVersion: FileVersion
        let session: PlaybackSessionResponse
        let authority: PlaybackV2SessionAuthority
    }

    struct InitialProtocolV3SubtitleIntent: Equatable {
        let ffmpegStreamIndex: Int?
        let combinedIndex: Int?
    }

    struct InitialProtocolV3SubtitlePreferences: Equatable {
        let preferredLanguage: String?
        /// Nil under Use Device Settings, which has its own list.
        let fallbackLanguage: String?
        let additionalPreferredLanguages: [String]
        let mode: SubtitleMode?
        let showForced: Bool
        let forcedOnly: Bool
        let preferAccessibilityTracks: Bool
        let disableWhenNoLanguageMatch: Bool
        let trackSignature: SubtitleTrackSignature?
    }

    private var activeProtocolV3: ActiveProtocolV3?
    private var protocolV3FirstFramePlanIds: Set<String> = []

    /// A server decision is only provisional until the owning player proves
    /// that Aether accepted the corresponding source. Keeping the prior bridge
    /// state here prevents a cancelled/failed load from publishing a session
    /// and plan that never became executable. A successful commit also retires
    /// the replaced server session exactly once.
    private struct PendingProtocolV3Transition {
        let priorSessionId: String?
        let priorSession: PlaybackSessionResponse?
        let priorProtocolV3: ActiveProtocolV3?
        // A superseded candidate may already have ended the prior plan's open.
        let priorOpenEnded: Bool
        let candidateSessionId: String
        let candidatePlanId: String
        let commitEvent: String?
        let commitDiagnostics: [String: String]
    }

    private var pendingProtocolV3Transition: PendingProtocolV3Transition?

    private func isCurrentProtocolV3Attempt(
        _ expected: ProtocolV3AttemptIdentity,
        sessionId expectedSessionId: String
    ) -> Bool {
        guard !Task.isCancelled,
              sessionId == expectedSessionId,
              currentSession?.sessionId == expectedSessionId,
              let activeProtocolV3 else {
            return false
        }
        return ProtocolV3AttemptIdentity(activeProtocolV3) == expected
    }

    /// An abandoned replan never owns the original session: commit, rollback
    /// or teardown handles it. A distinct allocation may also be owned by a
    /// newer transition, including the session it would restore on rollback.
    static func shouldRetireStaleSession(
        _ allocated: String, replacing original: String?, current: String?,
        pending: String?, prior: String?
    ) -> Bool {
        allocated != original && allocated != current && allocated != pending && allocated != prior
    }

    /// Cleanup must outlive the cancelled request that produced the stale
    /// response. Check ownership when the task runs, but use the authority
    /// that sent the replan even if another start has since been adopted.
    @discardableResult
    func stopStaleSession(
        _ allocated: String?, replacing original: String? = nil,
        authority: PlaybackV2SessionAuthority? = nil, reason: String = "stale_allocation",
        api: APIv2Client = SiloAPI.shared.apiV2Client
    ) -> Task<Void, Never>? {
        guard let allocated else { return nil }
        // Cancellation can also land after the POST, during route opening
        // or while the player is rolling back an uncommitted plan.
        let earlier = channelCleanup
        let retirement = Task {
            await earlier?.value
            guard Self.shouldRetireStaleSession(
                allocated, replacing: original, current: sessionId,
                pending: pendingProtocolV3Transition?.candidateSessionId,
                prior: pendingProtocolV3Transition?.priorSessionId
            ) else { return }
            await retireAbandonedSession(allocated, reason: reason, authority: authority, api: api)
        }
        if earlier != nil { channelCleanup = retirement }
        return retirement
    }

    // A cancelled start can finish after the player's normal stop. Keep
    // restoration blocked until that exact allocation has been reclaimed.
    private struct RemoteAllocation {
        var sessionId: String?
        let release = AsyncStream<Bool>.makeStream()
    }
    private var remoteAllocation: RemoteAllocation?

    func waitForRemoteRelease() async -> Bool {
        guard let remoteAllocation else { return true }
        for await confirmed in remoteAllocation.release.stream { return confirmed }
        return false
    }

    private func finishRemoteAllocation(confirmed: Bool) {
        remoteAllocation?.release.continuation.yield(confirmed)
        remoteAllocation?.release.continuation.finish()
        if confirmed { remoteAllocation = nil }
    }

    private func resolveRemoteStart(_ response: PlaybackV3DecisionResponse) {
        if let session = Self.allocatedSessionId(in: response) {
            remoteAllocation?.sessionId = session
        } else {
            finishRemoteAllocation(confirmed: Self.allocatedNothing(response))
        }
    }

    /// For an answer without a session.
    private static func allocatedNothing(_ response: PlaybackV3DecisionResponse) -> Bool {
        // A replay of this start, refused after the device switched to
        // Direct only. The session it first allocated lives on.
        response.terminal?.reason != "replacement_required"
    }

    private static func allocatedNothing(_ error: Error, retried: Bool) -> Bool {
        // A refusal of the retry cannot prove the first POST allocated nothing.
        guard !retried else { return false }
        switch error {
        case APIv2Error.problem(let problem): return (400..<500).contains(problem.status)
        case APIv2Error.httpStatus(let status): return (400..<500).contains(status)
        case APIv2Error.serverUpdateRequired, APIv2Error.jellyfinCompatEndpoint: return true
        default: return false
        }
    }

    private func resolveRemoteStop(_ session: String, confirmed: Bool) {
        if remoteAllocation?.sessionId == session { finishRemoteAllocation(confirmed: confirmed) }
    }

    /// What the server has open for a TV channel. Empty for a title.
    private(set) var channelSessions = LiveTVOpenSessions()
    private var playsChannel = false

    /// A start that may have allocated a session nobody can name counts until
    /// the server must have given that up.
    private func answer(_ start: UUID, with session: String?, isCertain: Bool) {
        guard session == nil, !isCertain else { return channelSessions.answer(start, with: session) }
        Task {
            try? await Task.sleep(for: .seconds(LiveTVOpenSessions.lapse))
            channelSessions.answer(start, with: nil)
        }
    }

    /// The server did not confirm the stop. Nothing waits for these.
    private func stopChannelSessionAgain(_ session: String, authority: PlaybackV2SessionAuthority?, after error: Error,
                                         api: APIv2Client) {
        guard channelSessions.contains(session) else { return }
        if Self.isPlaybackSessionMissing(error) || Self.serverEndReason(error) != nil { return channelSessions.end(session) }
        Task {
            for wait in LiveTVOpenSessions.stopsAgain {
                try? await Task.sleep(for: .seconds(wait))
                guard let authority else { continue }
                do {
                    try await authority.stop(session, finalSample: nil, api: api)
                    return channelSessions.end(session)
                } catch where Self.isPlaybackSessionMissing(error) || Self.serverEndReason(error) != nil {
                    return channelSessions.end(session)
                } catch {}
            }
            try? await Task.sleep(for: .seconds(LiveTVOpenSessions.lapse))
            channelSessions.end(session)
        }
    }

    // A cancelled channel POST can still hold the account's only stream.
    // Track cleanup on this player's bridge, leaving other players independent.
    private var channelCleanup: Task<Void, Never>?

    /// Cancelling a waiter must leave cleanup running for the next tune.
    /// A failed stop still leaves admission to the server.
    private func waitForChannelCleanup() async throws {
        try Task.checkCancellation()
        guard let channelCleanup else { return }
        try await PlaybackCancellationShield {
            await channelCleanup.value
        } reclaim: { _ in }.value()
        try Task.checkCancellation()
    }

    /// Sends a prepared start (``PlaybackV2SessionAuthority/prepareStart(_:transport:advice:)``)
    /// shielded from cancellation, and retires what it allocated if the caller
    /// has walked away.
    func allocateStart(_ request: PlaybackV3StartRequest, authority: PlaybackV2SessionAuthority, remote: Bool,
                       api: APIv2Client = SiloAPI.shared.apiV2Client) async throws -> PlaybackV2SessionAuthority.Start {
        try Task.checkCancellation()
        if remote { remoteAllocation = RemoteAllocation() }
        let channelStart = request.origin == "tv" ? UUID() : nil
        if let channelStart {
            playsChannel = true
            channelSessions.begin(channelStart)
        }
        let shield = PlaybackCancellationShield { [self] in
            var retried = false
            do {
                let started = try await authority.send(request, api: api) { retried = true }
                if let channelStart {
                    await answer(channelStart, with: Self.allocatedSessionId(in: started.decision),
                                 isCertain: Self.allocatedNothing(started.decision))
                }
                if remote { await resolveRemoteStart(started.decision) }
                return started
            } catch {
                let isCertain = Self.allocatedNothing(error, retried: retried)
                if let channelStart { await answer(channelStart, with: nil, isCertain: isCertain) }
                if remote { await finishRemoteAllocation(confirmed: isCertain) }
                throw error
            }
        } reclaim: { [self] abandoned in
            guard let orphaned = Self.allocatedSessionId(in: abandoned.decision) else { return }
            await retireAbandonedSession(orphaned, reason: "cancelled_start", authority: authority, api: api)
        }
        if request.origin == "tv" { channelCleanup = shield.completion }
        return try await shield.value()
    }

    /// Retires a server session this client allocated but will never execute.
    ///
    /// Recovery is impossible here — the server reclaims idle sessions on its
    /// own — but a failure still costs the user a lingering session slot, so it
    /// is logged rather than swallowed.
    private func retireAbandonedSession(
        _ abandonedSessionId: String,
        reason: String,
        authority explicitAuthority: PlaybackV2SessionAuthority? = nil,
        api: APIv2Client = SiloAPI.shared.apiV2Client
    ) async {
        progressSequence.forget(abandonedSessionId)
        guard let authority = explicitAuthority ?? authority else {
            resolveRemoteStop(abandonedSessionId, confirmed: false)
            logger.error(
                "abandoned-session stop skipped for \(abandonedSessionId, privacy: .public) (\(reason, privacy: .public)): no playback authority; server-side session may linger until idle timeout"
            )
            return
        }
        do {
            try await authority.stop(abandonedSessionId, finalSample: nil, api: api)
            channelSessions.end(abandonedSessionId)
            resolveRemoteStop(abandonedSessionId, confirmed: true)
        } catch {
            stopChannelSessionAgain(abandonedSessionId, authority: authority, after: error, api: api)
            resolveRemoteStop(abandonedSessionId, confirmed: false)
            logger.error(
                "abandoned-session stop failed for \(abandonedSessionId, privacy: .public) (\(reason, privacy: .public)); server-side session may linger until idle timeout: \(MediaLogRedactor.sanitize(error), privacy: .public)"
            )
        }
    }

    /// Records a server-issued candidate plan as pending until Aether commits
    /// the matching load epoch, preserving the last committed state for rollback.
    private func stageProtocolV3Transition(
        candidateSessionId: String,
        candidatePlanId: String,
        commitEvent: String? = nil,
        commitDiagnostics: [String: String] = [:]
    ) {
        // A newer load superseding an uncommitted candidate restores the last
        // committed bridge state and retires the abandoned allocation first.
        // A replan issued against that uncommitted candidate reuses its
        // session id, so the "abandoned" allocation is the one about to be
        // staged again; retiring it would DELETE the session the engine is
        // about to read from and strand playback in 404 backoff.
        let priorOpenEnded = rollbackAnyPendingProtocolV3Transition(retainingSessionId: candidateSessionId)
        pendingProtocolV3Transition = PendingProtocolV3Transition(
            priorSessionId: sessionId,
            priorSession: currentSession,
            priorProtocolV3: activeProtocolV3,
            priorOpenEnded: priorOpenEnded,
            candidateSessionId: candidateSessionId,
            candidatePlanId: candidatePlanId,
            commitEvent: commitEvent,
            commitDiagnostics: commitDiagnostics
        )
    }

    /// Commits the server decision only after Aether's load epoch commits.
    /// Returns false when a newer transition or teardown already won.
    func commitPendingProtocolV3Transition(_ prepared: PreparedPlayback) -> Bool {
        guard let pending = adoptPendingTransition(for: prepared) else { return false }
        if let event = pending.commitEvent, let activeProtocolV3 {
            // Route telemetry is best-effort and must not make this actor
            // reentrant between committing the candidate and returning the
            // result to its owner. Teardown or a newer load may otherwise run
            // during the HTTP await and then be followed by stale VM work.
            let committedActive = activeProtocolV3
            let committedSessionId = pending.candidateSessionId
            let committedDiagnostics = pending.commitDiagnostics
            Task {
                await emitProtocolV3Event(
                    active: committedActive,
                    sessionId: committedSessionId,
                    event: event,
                    classification: nil,
                    fallbackReason: nil,
                    diagnostics: committedDiagnostics
                )
            }
        }
        return true
    }

    /// Returns the committed wire session only when it still belongs to the
    /// exact plan the player is recovering. This lets the player rebuild the
    /// same immutable plan with refreshed request headers without asking the
    /// server to advance the route ladder.
    func committedProtocolV3Session(
        planId expectedPlanId: String,
        sessionId expectedSessionId: String
    ) -> PlaybackSessionResponse? {
        guard pendingProtocolV3Transition == nil,
              sessionId == expectedSessionId,
              currentSession?.sessionId == expectedSessionId,
              activeProtocolV3?.plan.planId == expectedPlanId else {
            return nil
        }
        return currentSession
    }

    /// Opens the committed plan again after the Direct gateway moved (the
    /// app was in the background and played nothing there), and returns the
    /// session and plan to load: the same plan on new loopback URLs. Nil when
    /// that plan is no longer the committed one.
    ///
    /// Throws ``PlaybackPlanNotRunnable`` when the direct path is not ready;
    /// the caller then replans as after any failed load.
    func reopenCommittedProtocolV3Plan(
        planId expectedPlanId: String,
        sessionId expectedSessionId: String,
        selectedVersion: FileVersion
    ) async throws -> (session: PlaybackSessionResponse, protocolV3: PreparedPlaybackV3)? {
        func committed() -> ActiveProtocolV3? {
            guard pendingProtocolV3Transition == nil, sessionId == expectedSessionId,
                  let active = activeProtocolV3, active.plan.planId == expectedPlanId else { return nil }
            return active
        }
        guard let active = committed(), let authority, let raw = active.rawPlan,
              let serverPlan = try? APIv2Client.playbackPlan(from: raw) else { return nil }
        let (plan, route) = try await Self.openPlan(serverPlan, raw: raw, owner: authority.owner) {
            try await DirectConnections.shared.openPlan($0, owner: $1, reopening: true)
        }
        // The bridge may have moved on while the plan opened.
        guard var active = committed() else {
            await closeRoute(route)
            return nil
        }
        // A stop or a new start must not interleave between the committed
        // check and adoption. The gateway already retired the old handle.
        forgetRoute(active.route, unless: route)
        active.plan = plan
        active.route = route
        activeProtocolV3 = active
        let session = ApplePlaybackV3PlanAdapter.playbackSession(
            plan: plan, sessionId: expectedSessionId, selectedVersion: selectedVersion,
            serverFeatures: active.serverFeatures)
        currentSession = session
        return (session, PreparedPlaybackV3(
            playbackAttemptId: active.playbackAttemptId,
            planAttemptId: active.planAttemptId,
            planAttemptKey: active.planAttemptKey,
            outputContextId: active.snapshot.outputContextId,
            serverFeatures: active.serverFeatures,
            negotiatedAuthorizedMediaOrigins: active.negotiatedAuthorizedMediaOrigins,
            plan: plan,
            route: route))
    }

    /// A source can be mounted before commit. Match the staged or committed
    /// attempt and its actual open, including a reopen of the same plan.
    func mediaAuthority(for prepared: PreparedPlaybackV3, sessionId expected: String) -> PlaybackV2SessionAuthority? {
        guard !Task.isCancelled, sessionId == expected, currentSession?.sessionId == expected,
              let active = activeProtocolV3,
              active.playbackAttemptId == prepared.playbackAttemptId,
              active.planAttemptId == prepared.planAttemptId,
              active.plan.planId == prepared.plan.planId,
              active.route == prepared.route else { return nil }
        return authority
    }

    /// The owner and installation of the committed session `expectedSessionId`,
    /// for its control socket. Nil once a newer transition or teardown replaced
    /// that session, so a late bind cannot mint tickets for it.
    func committedProtocolV3Authority(sessionId expectedSessionId: String) -> PlaybackV2SessionAuthority? {
        guard pendingProtocolV3Transition == nil, sessionId == expectedSessionId else { return nil }
        return authority
    }

    /// Promotes a candidate that Aether could not open solely so the client
    /// can report that exact failed attempt and request the next server route.
    /// This is not an execution commit: it emits no success event, binds no
    /// realtime channel, and cannot report first frame. The failed candidate
    /// nevertheless becomes the current server attempt because a V3 replan
    /// must echo the identity of the plan that actually failed.
    func promotePendingProtocolV3TransitionForRecovery(
        _ prepared: PreparedPlayback
    ) -> Bool {
        adoptPendingTransition(for: prepared) != nil
    }

    /// Both commit and recovery retire the prior session. Only a successful
    /// playback commit may publish the candidate's route telemetry.
    private func adoptPendingTransition(for prepared: PreparedPlayback) -> PendingProtocolV3Transition? {
        guard let pending = pendingProtocolV3Transition,
              pending.candidateSessionId == prepared.session.sessionId,
              pending.candidatePlanId == prepared.protocolV3?.plan.planId,
              sessionId == pending.candidateSessionId,
              activeProtocolV3?.plan.planId == pending.candidatePlanId else {
            return nil
        }
        pendingProtocolV3Transition = nil
        if let priorSessionId = pending.priorSessionId,
           priorSessionId != pending.candidateSessionId {
            stopStaleSession(priorSessionId)
        }
        // The plan this one replaced is no longer played: its open ends here,
        // for a start that replaced a running session as for a replan.
        forgetRoute(pending.priorProtocolV3?.route, unless: activeProtocolV3?.route)
        return pending
    }

    /// Restores the last committed bridge state after an invalid URL,
    /// cancellation, or Aether load failure and retires a distinct candidate
    /// session. Same-session replans restore client state; the server keeps its
    /// own immutable attempt history for the next bounded replan.
    ///
    /// True when the plan restored is a Direct plan whose open has ended: the
    /// Direct connections client ends a session's open when it opens another
    /// plan of that session. The restored plan's URLs are then dead, and its
    /// player opens it again (``reopenCommittedProtocolV3Plan``).
    @discardableResult
    func rollbackPendingProtocolV3Transition(_ prepared: PreparedPlayback) -> Bool {
        guard let pending = pendingProtocolV3Transition,
              pending.candidateSessionId == prepared.session.sessionId,
              pending.candidatePlanId == prepared.protocolV3?.plan.planId else {
            return false
        }
        return rollbackAnyPendingProtocolV3Transition()
    }

    /// `retainingSessionId` names a session the caller is about to stage again;
    /// it is left alive on the server instead of being retired as abandoned.
    @discardableResult
    private func rollbackAnyPendingProtocolV3Transition(
        retainingSessionId: String? = nil
    ) -> Bool {
        guard let pending = pendingProtocolV3Transition else { return false }
        pendingProtocolV3Transition = nil
        // The candidate's open ends with it.
        let candidateRoute = activeProtocolV3?.route
        let priorRoute = pending.priorProtocolV3?.route
        forgetRoute(candidateRoute, unless: priorRoute)
        let priorOpenEnded = Self.openEnded(
            of: priorRoute, byOpening: candidateRoute,
            sameSession: pending.priorSessionId == pending.candidateSessionId,
            previouslyEnded: pending.priorOpenEnded)
        sessionId = pending.priorSessionId
        currentSession = pending.priorSession
        activeProtocolV3 = pending.priorProtocolV3
        if Self.shouldRetireRolledBackCandidate(
            candidateSessionId: pending.candidateSessionId,
            priorSessionId: pending.priorSessionId,
            retainingSessionId: retainingSessionId
        ) {
            stopStaleSession(pending.candidateSessionId)
        }
        return priorOpenEnded
    }

    /// Whether this or an earlier candidate ended the gateway open of `prior`. The
    /// Direct connections client keeps one live open per playback session,
    /// so any plan it opens for a session, Direct or regular, ends that
    /// session's earlier one. A plan it never opened ends nothing.
    static func openEnded(of prior: PlaybackPlanRoute?, byOpening candidate: PlaybackPlanRoute?,
                          sameSession: Bool, previouslyEnded: Bool = false) -> Bool {
        guard let prior, prior.usesGateway else { return false }
        return previouslyEnded || (sameSession && candidate != nil && candidate != prior)
    }

    /// A rolled-back candidate is retired only when nothing else still owns
    /// it: not the committed prior session it replaced, and not a transition
    /// that is about to stage the same session id again (a replan against an
    /// uncommitted start reuses the start's session).
    static func shouldRetireRolledBackCandidate(
        candidateSessionId: String,
        priorSessionId: String?,
        retainingSessionId: String?
    ) -> Bool {
        candidateSessionId != priorSessionId && candidateSessionId != retainingSessionId
    }

    private func adoptSession(_ session: PlaybackSessionResponse) {
        sessionId = session.sessionId
        currentSession = session
        consecutiveProgressFailures = 0
        #if os(iOS) || os(tvOS)
        // Only record the session id for later diagnostics bundling when
        // diagnostics is actually collecting for the active binding. Recording
        // unconditionally would accumulate playback identifiers from periods
        // where capture is off (Crash Reports = Never, or a disabled/
        // storage-unavailable status) that could then surface in a later manual
        // report or after diagnostics is re-enabled. The breadcrumb below is
        // already gated by the same signal inside the journal.
        if DiagnosticsCoordinator.isDiagnosticsCaptureEnabled {
            RecentSessionTracker.shared.record(sessionID: session.sessionId)
        }
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .playback,
            tag: "PlaybackSession",
            message: "playback session adopted", // i18n-ignore: English data: logged or sent to the server (D44)
            attrs: [
                "session_id": .string(session.sessionId),
                "play_method": .string(session.playMethod),
            ]
        )
        #endif
    }

    // MARK: - Start Session

    func startSession(
        contentId: String,
        libraryId: Int? = nil,
        preferredFileId: Int? = nil,
        preferredAudioTrackIndex: Int? = nil,
        preferredSubtitleTrackIndex: Int? = nil,
        preferredProtocolV3SubtitleIndex: Int? = nil,
        initialSubtitlePreferences: InitialProtocolV3SubtitlePreferences? = nil,
        startFromBeginning: Bool,
        resumePosition: Double? = nil,
        allowNearEndResume: Bool = false,
        prefersLastUsedVersion: Bool = false,
        preferredQualityOverride: String? = nil,
        networkTier: PlaybackNetworkTier = .unmetered,
        bufferingQualityMode: BufferingQualityMode,
        // A fresh bandwidth probe result, sent with source `probe`.
        probeEstimateKbps: Int? = nil,
        // `clear` that a displaced Restore quality left for this start.
        learnedLimit: String? = nil,
        // `false` for a Watch Party room: its exact source and position.
        allowAlternateVersions: Bool? = nil,
        watchPartyPreparation: WatchPartyPreparation? = nil,
        // The viewer picked `preferredFileId` in a version picker.
        pinsVersion: Bool = false,
        startsAtFirstPart: Bool = false,
        // A TV channel's play, labelled `origin: "tv"`, with progress the
        // server does not keep. Without `preferredFileId` the start picks the
        // version.
        liveChannel: LiveChannelStart? = nil,
        prefetchedWatchDetail: WatchDetail? = nil,
        // `.fixed(.regular)` for a start that never takes the direct path: on
        // an Automatic device a Watch Party, or one for a receiver.
        mediaTransport: PlaybackTransportChoice = .advised,
        // The media is for an AirPlay receiver, which fetches it itself.
        forReceiver: Bool = false,
        remoteStart: SiloRemoteStart? = nil,
        // Called with the file this start asks for, before the request.
        onVersionSelected: (@MainActor (FileVersion) -> Void)? = nil
    ) async throws -> PreparedPlayback {
        let watchDetail: WatchDetail
        if let prefetchedWatchDetail {
            logger.info("Using prefetched watch detail for \(contentId, privacy: .public)")
            watchDetail = prefetchedWatchDetail
        } else {
            logger.info("Fetching watch detail for \(contentId, privacy: .public)")
            watchDetail = try await SiloAPI.shared.watchDetail(contentId: contentId, libraryId: libraryId)
        }
        logger.info("Got \(watchDetail.versions.count) versions, type=\(watchDetail.type, privacy: .public)")

        guard !watchDetail.versions.isEmpty else {
            throw APIError.httpError(statusCode: 404)
        }
        if allowAlternateVersions == false || liveChannel != nil {
            do {
                try Self.validateFixedSource(
                    requestedFileId: liveChannel?.tune.fileId ?? preferredFileId,
                    availableFileIds: watchDetail.versions.map(\.fileId),
                    position: resumePosition
                )
            } catch {
                throw liveChannel == nil ? error : Self.channelSourceFailure()
            }
        }

        let start = Self.startSelection(
            versions: watchDetail.versions,
            requestedFileId: preferredFileId,
            lastFileId: watchDetail.userData?.lastFileId,
            lastFileInProgress: watchDetail.userData?.hasResumePoint ?? false,
            lastEditionKey: watchDetail.userData?.lastEditionKey,
            variants: watchDetail.playbackVariants,
            prefersLastUsedVersion: prefersLastUsedVersion,
            pinsRequestedVersion: pinsVersion,
            // Start Over on a later part restarts its presentation.
            startsAtFirstPart: startsAtFirstPart || startFromBeginning,
            preferredQualityOverride: preferredQualityOverride,
            settingsQuality: PlayerSettings.shared.playbackQualityAxes(for: networkTier),
            scheduledFileId: liveChannel?.tune.fileId
        )
        let selectedVersion = start.version
        await onVersionSelected?(selectedVersion)
        if let preferredFileId, start.source != .requested {
            logger.warning(
                "Requested fileId=\(preferredFileId, privacy: .public) is unavailable; falling back to automatic selection"
            )
        }
        let normalizedResumePosition: Double? = {
            guard let resumePosition, resumePosition.isFinite, resumePosition >= 0 else {
                return start.ignoresStoredPosition ? 0 : nil
            }
            return resumePosition
        }()
        let storedResumePosition: Double? = {
            guard let storedResumePosition = watchDetail.userData?.positionSeconds,
                  storedResumePosition.isFinite,
                  storedResumePosition >= 0 else {
                return nil
            }
            return storedResumePosition
        }()

        let resolvedAudioTrackIndex = preferredAudioTrackIndex
            ?? selectedVersion.effectiveAudioTrackIndex
        let selectedAudioLanguage = Self.startAudioLanguage(
            version: selectedVersion,
            audioOrdinal: resolvedAudioTrackIndex
        )
        // The device's caption policy (Use Device Settings) chooses only when
        // the viewer hasn't picked a subtitle for this title that this file
        // offers; a saved pick outranks it.
        let devicePreferences = SubtitleAutoResolver.savedPickApplies(
            watchDetail.effectiveSubtitleTrackSignature,
            to: selectedVersion.subtitleTracks ?? []
        ) ? nil : initialSubtitlePreferences
        let subtitleIntent = Self.initialProtocolV3SubtitleIntent(
            version: selectedVersion,
            explicitFFmpegIndex: preferredSubtitleTrackIndex,
            explicitCombinedIndex: preferredProtocolV3SubtitleIndex,
            preferredLanguage: devicePreferences == nil
                ? watchDetail.effectiveSubtitleLanguage
                : devicePreferences?.preferredLanguage,
            // Sent only under Use Device Settings, which has no fallback even
            // when a saved pick chooses.
            fallbackLanguage: initialSubtitlePreferences == nil
                ? watchDetail.effectiveSubtitleFallbackLanguage
                : nil,
            additionalPreferredLanguages: devicePreferences?.additionalPreferredLanguages ?? [],
            mode: devicePreferences == nil
                ? SubtitleMode(rawValue: watchDetail.effectiveSubtitleMode ?? "")
                : devicePreferences?.mode,
            showForced: devicePreferences?.showForced
                ?? watchDetail.showsForcedSubtitles,
            forcedOnly: devicePreferences?.forcedOnly ?? false,
            preferAccessibilityTracks: devicePreferences?.preferAccessibilityTracks ?? false,
            disableWhenNoLanguageMatch: devicePreferences?.disableWhenNoLanguageMatch ?? false,
            trackSignature: devicePreferences == nil
                ? watchDetail.effectiveSubtitleTrackSignature
                : devicePreferences?.trackSignature,
            currentAudioLanguage: selectedAudioLanguage
        )
        let keepsPosition = allowAlternateVersions == false || liveChannel != nil
        var effectiveStartPosition = keepsPosition ? normalizedResumePosition : resolvedStartPosition(
            startFromBeginning: startFromBeginning,
            explicitResumePosition: normalizedResumePosition,
            storedResumePosition: storedResumePosition,
            watchDetail: watchDetail,
            selectedVersion: selectedVersion,
            allowNearEndResume: allowNearEndResume
        )
        if let remoteStart, let position = effectiveStartPosition {
            effectiveStartPosition = Self.startPosition(
                position, for: remoteStart, in: selectedVersion, quality: start.qualityPreference, cap: start.bandwidthCapKbps
            )
        }
        logger.info(
            "Selected version fileId=\(selectedVersion.fileId, privacy: .public) source=\(String(describing: start.source), privacy: .public) resolution=\(selectedVersion.resolution ?? "unknown", privacy: .public) codec=\(selectedVersion.codecVideo ?? "unknown", privacy: .public) bitrate=\(selectedVersion.bitrate ?? 0)"
        )
        let profileId = await TokenStore.shared.getProfileId()
        guard let profileId,
              !profileId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PlaybackV3TerminalFailure(
                reason: "profile_required",
                message: "Select a profile before starting playback.", // i18n-ignore: English data: logged or sent to the server (D44)
                retryable: false,
                displayMessage: AppLanguage.string(.playerErrorSelectProfile)
            )
        }
        // Protocol v3 is the only playback contract. There is no legacy start
        // path to fall back to — `POST /api/v2/playback/start` rejects any
        // body whose `protocol_version` is not 3.
        return try await startProtocolV3(
            watchDetail: watchDetail,
            selectedVersion: selectedVersion,
            profileId: profileId,
            qualityPreference: start.qualityPreference,
            bandwidthCapKbps: start.bandwidthCapKbps,
            startPosition: effectiveStartPosition,
            // Only send an explicit audio pick (or an unsettled local pick that
            // has not reached the server yet). Omitting audioTrackIndex lets
            // the server resolve saved movie/series/profile preferences and
            // refine unsaved tracks to an unconverted same-language stream.
            audioTrackIndex: Self.startAudioTrackIndex(
                explicitAudioTrackIndex: preferredAudioTrackIndex,
                unsettledAudioTrackIndex: watchDetail.unsettledAudioTrackIndexByFileId[selectedVersion.fileId]
            ),
            subtitleTrackIndex: subtitleIntent.ffmpegStreamIndex,
            subtitleCombinedIndex: subtitleIntent.combinedIndex,
            bufferingQualityMode: bufferingQualityMode,
            probeEstimateKbps: probeEstimateKbps,
            learnedLimit: learnedLimit,
            allowAlternateVersions: start.keepsVersion ? false : allowAlternateVersions,
            watchPartyPreparation: watchPartyPreparation,
            fixedSource: allowAlternateVersions == false,
            liveChannel: liveChannel,
            mediaTransport: mediaTransport,
            forReceiver: forReceiver,
            remoteStart: remoteStart
        )
    }

    /// The language of the audio a start will play, for the subtitle policy.
    ///
    /// `audioOrdinal` is the position in `version.audioTracks`, the meaning
    /// both `effective_audio_track_index` and the V3 audio track index carry.
    /// It is not the stream index in `AudioTrack.index`: matching it against
    /// that left the language unknown whenever the two differ (an MKV with
    /// video at stream 0 and its one audio track at stream 1), and Auto then
    /// picked full subtitles where the audio already matched the subtitle
    /// language. Without a usable ordinal, or when the track it names has no
    /// language, the server's effective audio language (for that same track),
    /// then the default (or only) track's, stand in.
    /// The audio ordinal sent on `/playback/start`: an explicit viewer pick, or
    /// an unsettled local pick carried by `TrackSelectionPersistence.Settlement`
    /// when a prior write has not landed on the server yet. Echoing an ordinary
    /// server-resolved `effectiveAudioTrackIndex` would bypass server-side
    /// capability refinement (`PreferUnconvertedAudioTrackV3`).
    static func startAudioTrackIndex(
        explicitAudioTrackIndex: Int?,
        unsettledAudioTrackIndex: Int? = nil
    ) -> Int? {
        explicitAudioTrackIndex ?? unsettledAudioTrackIndex
    }

    static func startAudioLanguage(version: FileVersion?, audioOrdinal: Int?) -> String? {
        guard let version else { return nil }
        let tracks = version.audioTracks ?? []
        func usable(_ language: String?) -> String? {
            guard let language = language?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !language.isEmpty else { return nil }
            return language
        }
        if let audioOrdinal, tracks.indices.contains(audioOrdinal),
           let language = usable(tracks[audioOrdinal].language) {
            return language
        }
        if audioOrdinal == nil || audioOrdinal == version.effectiveAudioTrackIndex,
           let effective = usable(version.effectiveAudioLanguage) {
            return effective
        }
        guard audioOrdinal == nil else { return nil }
        return usable((tracks.first { $0.isDefault == true } ?? tracks.first)?.language)
    }

    /// Resolves "Auto" before the first V3 request. The player otherwise
    /// applies the same preference resolver only after opening the file,
    /// which can make it render a container-default/forced track while the
    /// server still believes the authoritative plan has subtitles off.
    static func initialProtocolV3SubtitleIntent(
        version: FileVersion,
        explicitFFmpegIndex: Int?,
        explicitCombinedIndex: Int?,
        preferredLanguage: String?,
        fallbackLanguage: String? = nil,
        additionalPreferredLanguages: [String] = [],
        mode: SubtitleMode?,
        showForced: Bool,
        forcedOnly: Bool = false,
        preferAccessibilityTracks: Bool = false,
        disableWhenNoLanguageMatch: Bool = false,
        trackSignature: SubtitleTrackSignature?,
        currentAudioLanguage: String?
    ) -> InitialProtocolV3SubtitleIntent {
        // An explicit pick of a track the server can't deliver, such as a
        // choice saved before the pickers disabled it, would refuse the whole
        // start. Start without subtitles instead.
        let none = InitialProtocolV3SubtitleIntent(ffmpegStreamIndex: nil, combinedIndex: nil)
        if let explicitCombinedIndex {
            let candidates = SubtitleTrackCandidates.playerTracks(from: version.subtitleTracks ?? [])
            if candidates.indices.contains(explicitCombinedIndex),
               candidates[explicitCombinedIndex].hasUnsupportedFormat {
                return none
            }
            return InitialProtocolV3SubtitleIntent(
                ffmpegStreamIndex: explicitFFmpegIndex.flatMap { $0 >= 0 ? $0 : nil },
                combinedIndex: explicitCombinedIndex >= 0 ? explicitCombinedIndex : nil
            )
        }
        if let explicitFFmpegIndex {
            guard explicitFFmpegIndex >= 0 else {
                return none
            }
            if (version.subtitleTracks ?? []).contains(where: {
                $0.external != true && $0.selectionIndex == explicitFFmpegIndex && $0.hasUnsupportedFormat
            }) {
                return none
            }
            let embeddedCombinedIndex = ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: explicitFFmpegIndex,
                in: version
            )
            // Detail pages pass the catalog's selection index, which for a
            // sidecar names no stream; read as one, the start asked for no
            // subtitle and played with subtitles off.
            if embeddedCombinedIndex == nil,
               let externalCombinedIndex = ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                   externalSelectionIndex: explicitFFmpegIndex,
                   in: version
               ) {
                return InitialProtocolV3SubtitleIntent(
                    ffmpegStreamIndex: nil,
                    combinedIndex: externalCombinedIndex
                )
            }
            return InitialProtocolV3SubtitleIntent(
                ffmpegStreamIndex: explicitFFmpegIndex,
                combinedIndex: embeddedCombinedIndex
            )
        }

        let candidates = SubtitleTrackCandidates.playerTracks(from: version.subtitleTracks ?? [])
        let resolution = SubtitleAutoResolver.resolve(.init(
            preferredLanguage: preferredLanguage,
            fallbackLanguage: fallbackLanguage,
            additionalPreferredLanguages: additionalPreferredLanguages,
            mode: mode,
            showForced: showForced,
            forcedOnly: forcedOnly,
            preferAccessibilityTracks: preferAccessibilityTracks,
            disableWhenNoLanguageMatch: disableWhenNoLanguageMatch,
            trackSignature: trackSignature,
            availableSubtitles: candidates,
            currentAudioLanguage: currentAudioLanguage,
            sourceContainer: version.container
        ))
        let selected: PlayerTrack?
        switch resolution {
        case .select(let track):
            selected = track
        case .disable:
            selected = nil
        case .noChange:
            // "Leave the player alone" means its demuxer keeps the media's
            // default track; the sidecar route also promotes a forced track.
            // Freeze that deterministic choice into the plan up front. A
            // track the server can't deliver would refuse the whole start.
            let deliverable = candidates.filter { !$0.hasUnsupportedFormat }
            selected = deliverable.first(where: { $0.isDefault })
                ?? deliverable.first(where: { $0.isForced })
        }
        guard let selected else {
            return InitialProtocolV3SubtitleIntent(ffmpegStreamIndex: nil, combinedIndex: nil)
        }
        return InitialProtocolV3SubtitleIntent(
            ffmpegStreamIndex: selected.ffIndex,
            combinedIndex: ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                for: selected,
                in: version
            )
        )
    }

    private func startProtocolV3(
        watchDetail: WatchDetail,
        selectedVersion: FileVersion,
        profileId: String,
        qualityPreference: String?,
        bandwidthCapKbps: Int?,
        startPosition: Double?,
        audioTrackIndex: Int?,
        subtitleTrackIndex: Int?,
        subtitleCombinedIndex: Int? = nil,
        bufferingQualityMode: BufferingQualityMode,
        probeEstimateKbps: Int? = nil,
        learnedLimit: String? = nil,
        allowAlternateVersions: Bool? = nil,
        watchPartyPreparation: WatchPartyPreparation? = nil,
        fixedSource: Bool = false,
        liveChannel: LiveChannelStart? = nil,
        mediaTransport: PlaybackTransportChoice = .advised,
        forReceiver: Bool = false,
        remoteStart: SiloRemoteStart?
    ) async throws -> PreparedPlayback {
        if liveChannel != nil {
            // A slot boundary may replace a start without an explicit stop.
            // Wait before computing the new live position.
            try await waitForChannelCleanup()
        }
        let resolvedSubtitleCombinedIndex = subtitleCombinedIndex ?? subtitleTrackIndex.flatMap {
            ApplePlaybackV3PlanAdapter.serverCombinedSubtitleIndex(
                ffmpegStreamIndex: $0,
                in: selectedVersion
            )
        }
        func stage(_ transport: PlaybackTransportChoice) async throws -> StagedProtocolV3Start {
            try await stageProtocolV3Start(
                watchDetail: watchDetail,
                selectedVersion: selectedVersion,
                profileId: profileId,
                qualityPreference: qualityPreference,
                bandwidthCapKbps: bandwidthCapKbps,
                startPosition: startPosition,
                audioTrackIndex: audioTrackIndex,
                subtitleCombinedIndex: resolvedSubtitleCombinedIndex,
                bufferingQualityMode: bufferingQualityMode,
                probeEstimateKbps: probeEstimateKbps,
                learnedLimit: learnedLimit,
                allowAlternateVersions: allowAlternateVersions,
                watchPartyPreparation: watchPartyPreparation,
                fixedSource: fixedSource,
                liveChannel: liveChannel,
                mediaTransport: transport,
                forReceiver: forReceiver,
                remoteStart: remoteStart
            )
        }
        let staged: StagedProtocolV3Start
        do {
            staged = try await stage(mediaTransport)
        } catch is PlaybackPlanNotRunnable {
            // The server planned Direct and the direct path cannot carry the
            // plan. Its session is already retired; the attempt that follows
            // names the regular path. A Direct-only device stops instead
            // (``DirectOnlyUnavailable``).
            staged = try await stage(.fixed(.regular))
        } catch let failure as PlaybackV3TerminalFailure
            where failure.reason == "replacement_required" && remoteStart == nil {
            // A replayed start whose stored plan the device may no longer
            // play, after it switched to Direct only. The server asks for a
            // new attempt, and the viewer is shown no error for it. A Remote
            // start has no other attempt: it fails, and its source resumes.
            staged = try await stage(mediaTransport)
        }
        // There is another actor handoff after the plan was staged. Do not
        // yield between this last ownership check and adoption.
        try checkStartCancellation(staged.sessionId, route: staged.route, authority: staged.authority)
        return adoptProtocolV3Start(staged, watchDetail: watchDetail)
    }

    /// Whether a recovery's answer is a plan that already failed. A recovery
    /// that moves the media between the direct path and the regular one is
    /// the exception: the path failed, not the recipe, so the server keeps
    /// the plan that was playing eligible and may send it again on the other
    /// path (`docs/direct-connections-api.md` in silo-server, Media
    /// Transport and client rule 9).
    static func isReplanLoop(
        _ nextKey: String, attemptedKeys: [String], failedKey: String, movesPath: Bool
    ) -> Bool {
        if movesPath, nextKey == failedKey { return false }
        return attemptedKeys.contains(nextKey)
    }

    /// Whether a recovery of a plan that played on `failed`, which names
    /// `requested` and is answered with a plan on `answered`, moved the media
    /// to the other path: the answer is on the path the recovery asked for,
    /// and that is not the one the plan failed on. A request that names no
    /// transport is planned as regular. The answer counts because the server
    /// may serve a recovery that asked for the direct path on the regular
    /// one, and has then excluded the recipe that failed there.
    static func movesPath(
        failed: PlaybackMediaTransport, requested: PlaybackMediaTransport?, answered: PlaybackMediaTransport
    ) -> Bool {
        answered != failed && answered == (requested ?? .regular)
    }

    /// The plan to play for a decision, and its route. The Direct
    /// connections client gets every plan exactly as the server sent it; a
    /// Direct plan comes back with its media URLs on the loopback gateway.
    /// Without a client for `owner`, or for a plan the client leaves on the
    /// app's own stack, the plan plays as it came.
    ///
    /// Throws ``PlaybackPlanNotRunnable`` for a Direct plan that cannot be
    /// opened: it must never be fetched on the regular stack. Throws
    /// ``DirectOnlyUnavailable`` instead on a device set to Direct only.
    static func openPlan(
        _ serverPlan: PlaybackV3Plan, raw: Data?, owner: CapturedOrdinaryRequestAuth,
        open: (Data, CapturedOrdinaryRequestAuth) async throws -> OpenedPlaybackPlan? = {
            try await DirectConnections.shared.openPlan($0, owner: $1)
        }
    ) async throws -> (plan: PlaybackV3Plan, route: PlaybackPlanRoute?) {
        var opened: OpenedPlaybackPlan?
        if let raw {
            do {
                opened = try await open(raw, owner)
            } catch let error where error is PlaybackPlanNotRunnable || error is DirectOnlyUnavailable
                || error is CancellationError {
                // The client's answer for this plan, or a caller that walked
                // away while it opened: nothing went live, and that is not a
                // plan the direct path refused.
                throw error
            } catch {
                // The client closed or failed. A regular plan needs nothing
                // of it.
            }
        }
        guard let opened else {
            guard serverPlan.transport == .regular else { throw PlaybackPlanNotRunnable() }
            return (serverPlan, nil)
        }
        guard opened.route.usesGateway else { return (serverPlan, opened.route) }
        do {
            return (try APIv2Client.playbackPlan(from: opened.plan), opened.route)
        } catch {
            await DirectConnections.shared.closePlan(opened.route)
            throw PlaybackPlanNotRunnable()
        }
    }

    /// ``openPlan(_:raw:owner:open:)`` for a start. A Direct plan that cannot
    /// be opened ends an ordinary start, and the caller sends another for the
    /// regular path. The server issued a Remote start its only attempt and
    /// refuses it with another body, so that one keeps its session, and the
    /// player replans the plan onto the regular path as it does for a replan.
    static func openStartPlan(
        _ serverPlan: PlaybackV3Plan, raw: Data?, owner: CapturedOrdinaryRequestAuth, remote: Bool,
        open: (Data, CapturedOrdinaryRequestAuth) async throws -> OpenedPlaybackPlan? = {
            try await DirectConnections.shared.openPlan($0, owner: $1)
        }
    ) async throws -> (plan: PlaybackV3Plan, route: PlaybackPlanRoute?, directPlanNotRunnable: Bool) {
        do {
            let opened = try await openPlan(serverPlan, raw: raw, owner: owner, open: open)
            return (opened.plan, opened.route, false)
        } catch is PlaybackPlanNotRunnable where remote {
            return (serverPlan, nil, true)
        }
    }

    /// Ends the open of a plan the player never took.
    private func closeRoute(_ route: PlaybackPlanRoute?) async {
        guard let route else { return }
        await DirectConnections.shared.closePlan(route)
    }

    /// ``closeRoute(_:)`` from a synchronous path. `kept` is a route that
    /// stays in use and is left alone when it is the same one.
    private func forgetRoute(_ route: PlaybackPlanRoute?, unless kept: PlaybackPlanRoute? = nil) {
        guard let route, route != kept else { return }
        Task { await DirectConnections.shared.closePlan(route) }
    }

    /// The shield hands the POST result to the start before Direct opens
    /// the plan. Until adoption, stopSession cannot see either resource.
    /// Both cleanups must outlive cancellation of the start itself.
    func checkStartCancellation(
        _ allocated: String, route: PlaybackPlanRoute?, authority: PlaybackV2SessionAuthority,
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        close: @escaping @Sendable (PlaybackPlanRoute) async -> Void = { await DirectConnections.shared.closePlan($0) }
    ) throws {
        guard Task.isCancelled else { return }
        if let route { Task { await close(route) } }
        stopStaleSession(allocated, authority: authority, reason: "cancelled_start", api: api)
        throw CancellationError()
    }

    /// The session a start/replan decision allocated, if any. A terminal
    /// outcome allocates nothing; both a playable plan and a structurally
    /// incompatible one can carry a live session that needs retiring.
    static func allocatedSessionId(in response: PlaybackV3DecisionResponse) -> String? {
        switch response.validatedForApple() {
        case .playable(_, let allocated):
            return allocated
        case .incompatible(let allocated):
            return allocated
        case .terminal:
            return nil
        }
    }

    private func stageProtocolV3Start(
        watchDetail: WatchDetail,
        selectedVersion: FileVersion,
        profileId: String,
        qualityPreference: String?,
        bandwidthCapKbps: Int?,
        startPosition: Double?,
        audioTrackIndex: Int?,
        subtitleCombinedIndex: Int?,
        bufferingQualityMode: BufferingQualityMode,
        probeEstimateKbps: Int?,
        learnedLimit: String?,
        allowAlternateVersions: Bool?,
        watchPartyPreparation: WatchPartyPreparation?,
        fixedSource: Bool,
        liveChannel: LiveChannelStart? = nil,
        mediaTransport: PlaybackTransportChoice,
        forReceiver: Bool,
        remoteStart: SiloRemoteStart?
    ) async throws -> StagedProtocolV3Start {
        // A single capability declaration covers every file the server may
        // pick, including a substitution during a later quality change.
        let snapshot = forReceiver ? ApplePlaybackV3Capabilities.receiverSnapshot(
            sourceIsHDR: selectedVersion.hdr == true, wantsSubtitles: (subtitleCombinedIndex ?? -1) >= 0
        ) : ApplePlaybackV3Capabilities.snapshot(
            sourceVersions: allowAlternateVersions == false ? [selectedVersion] : watchDetail.versions
        )
        cmpLog("[CMP-OUTPUT] phase=start \(snapshot.outputDiagnosticsLogFields)")
        // Every request of this session runs for the owner captured here; the
        // body's profile must be the one the request declares.
        guard let owner = await TokenStore.shared.captureOrdinaryRequestAuth(),
              owner.profileId == profileId else {
            throw HTTPError.requestIdentityChanged
        }
        // A start refused because the server's playback installation changed
        // runs once more with the refreshed capability and a new attempt id.
        let gate = PlaybackV3CapabilityGate.shared
        let (capability, playbackAttemptId, authority, started) = try await gate.withInstallationRefresh { capability in
            let authority = PlaybackV2SessionAuthority(owner: owner, installationID: capability.installationID)
            if let remoteStart, await TokenStore.shared.profileSelectionGeneration(matchingIdentityOf: owner) != remoteStart.selection {
                throw HTTPError.requestIdentityChanged
            }
            let playbackAttemptId = remoteStart?.attemptId ?? "apple:\(UUID().uuidString.lowercased())"
            // Opts into buffering quality only where the server advertises it.
            // A fresh probe result goes out as the estimate, with source
            // `probe` where the server takes sources; in `never` the start
            // carries learned_limit "ignore".
            let buffering = PlaybackV3BufferingQualityRequest(
                baseFeatures: ApplePlaybackV3Capabilities.startFeatures(
                    authorizedMediaOrigins: capability.authorizedMediaOrigins,
                    subtitleRenditionsAll: capability.subtitleRenditionsAll,
                    forReceiver: forReceiver,
                    receiverSubtitles: snapshot.carriesReceiverSubtitles
                ),
                serverAdvertisesFeature: capability.bufferingQuality,
                mode: bufferingQualityMode,
                bandwidthEstimateKbps: probeEstimateKbps,
                bandwidthEstimateSource: PlaybackProtocolV3.BandwidthEstimateSource.probe,
                learnedLimit: learnedLimit
            )
            let now = Date()
            var channelStart = liveChannel
            channelStart?.tune.play(selectedVersion, of: watchDetail.versions, at: now)
            let channel = Self.channelStartFields(channelStart, startPosition: startPosition, now: now)
            let request = PlaybackV3StartRequest(
                protocolVersion: PlaybackProtocolV3.version,
                clientFeatures: buffering.clientFeatures,
                fileId: selectedVersion.fileId,
                profileId: profileId,
                playbackAttemptId: playbackAttemptId,
                qualityPreference: Self.protocolV3QualityPreference(qualityPreference),
                // A receiver draws WebVTT, which carries no ASS styling.
                subtitleFidelityPreference: forReceiver ? "compatible" : "preserve",
                // A channel's play keeps its progress on the client, so it
                // writes no resume point and no history for the title.
                progressPersistence: channel.progressPersistence,
                startPosition: channel.startPosition,
                audioTrackId: audioTrackIndex.flatMap {
                    $0 >= 0 ? protocolV3TrackId(fileId: selectedVersion.fileId, kind: "audio", index: $0) : nil
                },
                audioTrackIndex: audioTrackIndex.flatMap { $0 >= 0 ? $0 : nil },
                subtitleTrackId: subtitleCombinedIndex.flatMap {
                    $0 >= 0 ? protocolV3TrackId(fileId: selectedVersion.fileId, kind: "subtitle", index: $0) : nil
                },
                subtitleTrackIndex: subtitleCombinedIndex,
                metered: false,
                bandwidthEstimateKbps: buffering.bandwidthEstimateKbps,
                bandwidthCapKbps: bandwidthCapKbps,
                clientCapabilities: snapshot.capabilities,
                clientPlaybackContext: snapshot.context,
                allowAlternateVersions: allowAlternateVersions,
                watchPartyPreparation: watchPartyPreparation,
                bandwidthEstimateSource: buffering.bandwidthEstimateSource,
                learnedLimit: buffering.learnedLimit,
                origin: channel.origin
            )

            logger.info(
                "Starting protocol V3 attempt=\(playbackAttemptId, privacy: .public) fileId=\(selectedVersion.fileId, privacy: .public)"
            )
            // Callers cancel this task on the autoplay start timeout and on player
            // dismissal. The POST allocates a server session, and cancelling it
            // mid-flight would strand that session until the server's idle
            // timeout. Shield the request from cancellation and retire whatever it
            // allocated if the caller has already walked away.
            // The transport retry runs inside the shield so the reclaim path
            // below sees the final outcome, not the ambiguous one.
            // The transport is read outside the shield: a caller that walks
            // away ends the wait for it, and nothing has been sent yet.
            let outgoing = try await authority.prepareStart(request, transport: mediaTransport)
            let started = try await allocateStart(outgoing, authority: authority, remote: remoteStart != nil)
            return (capability, playbackAttemptId, authority, started)
        }
        let response = started.decision
        // Optional opt-in: on a server that never advertises it the token is
        // simply absent and the attempt stays entirely on the API origin. A
        // start that named the direct path left it out.
        let requestsAuthorizedMediaOrigins = started.request.clientFeatures
            .contains(PlaybackProtocolV3.authorizedMediaOriginsFeature)
        let requestsSubtitleRenditionsAll = capability.subtitleRenditionsAll

        switch response.validatedForApple() {
        case .terminal(let terminal):
            Task {
                await Self.reportTerminalStart(
                    playbackAttemptId: playbackAttemptId,
                    snapshot: snapshot,
                    terminal: terminal,
                    authority: authority
                )
            }
            throw Self.terminalFailure(terminal, onChannel: liveChannel != nil, versions: watchDetail.versions)
        case .incompatible(let allocatedSessionId):
            if let allocatedSessionId {
                await retireAbandonedSession(
                    allocatedSessionId,
                    reason: "incompatible_start_response",
                    authority: authority
                )
            }
            throw PlaybackV3TerminalFailure(
                reason: "invalid_playback_plan",
                message: "The server returned an incompatible protocol V3 playback plan.", // i18n-ignore: English data: logged or sent to the server (D44)
                retryable: false,
                displayMessage: AppLanguage.string(.playerErrorIncompatiblePlan)
            )
        case .playable(let serverPlan, let resolvedSessionId):
            try checkStartCancellation(resolvedSessionId, route: nil, authority: authority)
            if fixedSource, serverPlan.effectiveMediaFileId != selectedVersion.fileId {
                await retireAbandonedSession(
                    resolvedSessionId, reason: "room_source_changed", authority: authority
                )
                throw Self.fixedSourceFailure()
            }
            // Confirm the server honored authenticated media before handing
            // the plan and the account's bearer to the Direct client.
            guard forReceiver || response.serverFeatures.contains(
                PlaybackProtocolV3.headerAuthenticatedMediaFeature
            ) else {
                await retireAbandonedSession(
                    resolvedSessionId,
                    reason: "start_without_header_authenticated_media",
                    authority: authority
                )
                throw PlaybackV3TerminalFailure(
                    reason: "server_upgrade_required",
                    message: "This server did not honor authenticated media transport for the playback plan.", // i18n-ignore: English data: logged or sent to the server (D44)
                    retryable: false,
                    displayMessage: AppLanguage.string(.playerErrorUnauthenticatedTransport)
                )
            }
            let plan: PlaybackV3Plan
            let route: PlaybackPlanRoute?
            let directPlanNotRunnable: Bool
            do {
                (plan, route, directPlanNotRunnable) = try await Self.openStartPlan(
                    serverPlan, raw: response.rawPlaybackPlan, owner: authority.owner, remote: remoteStart != nil)
            } catch {
                try checkStartCancellation(resolvedSessionId, route: nil, authority: authority)
                await retireAbandonedSession(
                    resolvedSessionId,
                    reason: error is CancellationError ? "cancelled_start" : "direct_plan_not_runnable",
                    authority: authority)
                throw error
            }
            try checkStartCancellation(resolvedSessionId, route: route, authority: authority)
            do {
                try ApplePlaybackV3PlanAdapter.validate(plan)
            } catch {
                await closeRoute(route)
                await retireAbandonedSession(
                    resolvedSessionId,
                    reason: "unexecutable_start_plan",
                    authority: authority
                )
                throw error
            }
            guard let effectiveVersion = watchDetail.versions.first(where: {
                $0.fileId == plan.effectiveMediaFileId
            }) else {
                await closeRoute(route)
                await retireAbandonedSession(
                    resolvedSessionId,
                    reason: "start_effective_file_unavailable",
                    authority: authority
                )
                throw PlaybackV3TerminalFailure(
                    reason: "effective_file_unavailable",
                    message: "The server selected a media version that is not present in the item response.", // i18n-ignore: English data: logged or sent to the server (D44)
                    retryable: false,
                    displayMessage: AppLanguage.string(.playerErrorVersionNotInItem)
                )
            }
            let session = ApplePlaybackV3PlanAdapter.playbackSession(
                plan: plan,
                sessionId: resolvedSessionId,
                selectedVersion: effectiveVersion,
                serverFeatures: response.serverFeatures
            )
            return StagedProtocolV3Start(
                playbackAttemptId: playbackAttemptId,
                clientQualityId: ApplePlaybackQuality.protocolV3QualityId(qualityPreference),
                bandwidthCapKbps: bandwidthCapKbps,
                snapshot: snapshot,
                serverFeatures: response.serverFeatures,
                // Negotiated only when we asked and the server both advertises
                // and honours it; otherwise the plan's media URLs must stay
                // API-relative and are validated as such.
                negotiatedAuthorizedMediaOrigins: requestsAuthorizedMediaOrigins
                    && response.serverFeatures.contains(
                        PlaybackProtocolV3.authorizedMediaOriginsFeature
                    ),
                negotiatedSubtitleRenditionsAll: requestsSubtitleRenditionsAll
                    && response.serverFeatures.contains(PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature),
                fixedMediaFileId: fixedSource ? selectedVersion.fileId : nil,
                onChannel: liveChannel != nil,
                plan: plan,
                route: route,
                rawPlan: response.rawPlaybackPlan,
                requestedTransport: started.request.mediaTransport.flatMap(PlaybackMediaTransport.init(rawValue:)),
                directPlanNotRunnable: directPlanNotRunnable,
                sessionId: resolvedSessionId,
                selectedVersion: effectiveVersion,
                session: session,
                authority: authority
            )
        }
    }

    private func adoptProtocolV3Start(
        _ staged: StagedProtocolV3Start,
        watchDetail: WatchDetail
    ) -> PreparedPlayback {
        stageProtocolV3Transition(
            candidateSessionId: staged.sessionId,
            candidatePlanId: staged.plan.planId
        )
        authority = staged.authority
        let planAttemptId = "apple-plan:\(UUID().uuidString.lowercased())"
        // Attempt keys are server-owned; the client only ever echoes them.
        let planAttemptKey = staged.plan.planAttemptKey
        activeProtocolV3 = ActiveProtocolV3(
            playbackAttemptId: staged.playbackAttemptId,
            planAttemptId: planAttemptId,
            planAttemptKey: planAttemptKey,
            attemptedPlanKeys: [planAttemptKey],
            attemptCount: 1,
            clientQualityId: staged.clientQualityId,
            usesServerQualityPreference: false,
            bandwidthCapKbps: staged.bandwidthCapKbps,
            snapshot: staged.snapshot,
            serverFeatures: staged.serverFeatures,
            negotiatedAuthorizedMediaOrigins: staged.negotiatedAuthorizedMediaOrigins,
            negotiatedSubtitleRenditionsAll: staged.negotiatedSubtitleRenditionsAll,
            fixedMediaFileId: staged.fixedMediaFileId,
            onChannel: staged.onChannel,
            plan: staged.plan,
            route: staged.route,
            rawPlan: staged.rawPlan
        )
        protocolV3FirstFramePlanIds.removeAll()
        adoptSession(staged.session)
        let preparedV3 = PreparedPlaybackV3(
            playbackAttemptId: staged.playbackAttemptId,
            planAttemptId: planAttemptId,
            planAttemptKey: planAttemptKey,
            outputContextId: staged.snapshot.outputContextId,
            serverFeatures: staged.serverFeatures,
            negotiatedAuthorizedMediaOrigins: staged.negotiatedAuthorizedMediaOrigins,
            plan: staged.plan,
            route: staged.route,
            directPlanNotRunnable: staged.directPlanNotRunnable,
            requestedTransport: staged.requestedTransport,
            isForReceiver: staged.snapshot.isForReceiver,
            carriesReceiverSubtitles: staged.snapshot.carriesReceiverSubtitles
        )
        logger.info(
            "Protocol V3 plan selected id=\(staged.plan.planId, privacy: .public) delivery=\(staged.plan.delivery, privacy: .public)"
        )
        return PreparedPlayback(
            watchDetail: watchDetail,
            selectedVersion: staged.selectedVersion,
            session: staged.session,
            // The session's preference, whether or not this plan lists a rung
            // for it: a fixed saved resolution must not read as Auto. Which
            // menu row lights is the player's call.
            activeQualityId: ApplePlaybackQuality.protocolV3QualityId(staged.clientQualityId),
            protocolV3: preparedV3
        )
    }

    /// Maps a local failure/intent classification onto the protocol's replan
    /// operation. A user-initiated track or quality change is an intent, not a
    /// failure, and carries no `failure` block.
    ///
    /// A lost connection is not a failed route either (§6.2): the reconnect
    /// asks for the current route again with a `track_change` that changes
    /// nothing, which keeps that route eligible where `failure_recovery`
    /// would exclude it.
    ///
    /// This overload predates `output_change_v1` and keeps an output-route
    /// change on `failure_recovery`. Prefer the `serverFeatures` overload:
    /// only that one can tell whether the server offers the intent operation.
    static func replanOperation(forClassification classification: String) -> String {
        switch classification {
        case "audio_track_changed", "subtitle_track_changed", PlaybackReconnectPolicy.classification:
            return PlaybackProtocolV3.ReplanOperation.trackChange
        case "quality_changed":
            return PlaybackProtocolV3.ReplanOperation.qualityChange
        default:
            return PlaybackProtocolV3.ReplanOperation.failureRecovery
        }
    }

    /// An output-route change is an intent, not a failed recipe: the device
    /// never rejected the plan, the display it was chosen for did. §6 gives
    /// `output_change` exactly that meaning — it keeps the previous route
    /// eligible, where `failure_recovery` excludes the current plan key and so
    /// forces a different route even when the new sink can still play it.
    ///
    /// The operation only exists on a server advertising `output_change_v1`;
    /// an older one rejects it as an invalid operation, so the historical
    /// failure-recovery spelling remains the fallback there.
    static func replanOperation(
        forClassification classification: String,
        serverFeatures: [String]
    ) -> String {
        if classification == "output_route_changed",
           serverFeatures.contains(PlaybackProtocolV3.outputChangeFeature) {
            return PlaybackProtocolV3.ReplanOperation.outputChange
        }
        return replanOperation(forClassification: classification)
    }

    /// AVAudioSession emits route-change notifications for configuration
    /// updates performed by the player itself (for example, selecting a new
    /// preferred multichannel layout). A V3 route replan is only warranted
    /// when the opaque output identity used to select the active plan changed.
    static func isMaterialOutputRouteChange(
        activeOutputContextId: String?,
        observedOutputContextId: String?
    ) -> Bool {
        activeOutputContextId != observedOutputContextId
    }

    static func terminalStartRouteEvent(
        playbackAttemptId: String,
        snapshot: ApplePlaybackV3CapabilitySnapshot,
        terminal: PlaybackV3Terminal
    ) -> PlaybackV3RouteEvent {
        PlaybackV3RouteEvent(
            protocolVersion: PlaybackProtocolV3.version,
            playbackAttemptId: playbackAttemptId,
            sessionId: nil,
            planId: nil,
            planAttemptId: nil,
            planAttemptKey: nil,
            event: "terminal",
            failureClassification: nil,
            fallbackReason: terminal.reason,
            appliedQuirkIds: [],
            quirkRegistryRevision: nil,
            outputContextId: snapshot.outputContextId,
            diagnostics: ["error_cause": String(terminal.message.prefix(256))]
        )
    }

    static func reportTerminalStart(
        playbackAttemptId: String,
        snapshot: ApplePlaybackV3CapabilitySnapshot,
        terminal: PlaybackV3Terminal,
        authority: PlaybackV2SessionAuthority
    ) async {
        let event = terminalStartRouteEvent(
            playbackAttemptId: playbackAttemptId,
            snapshot: snapshot,
            terminal: terminal
        )
        do {
            try await authority.reportRouteEvent(event)
        } catch {
            Logger(
                subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
                category: "Playback"
            ).warning(
                "Protocol V3 terminal-start route event failed: \(MediaLogRedactor.sanitize(error), privacy: .public)"
            )
        }
    }

    static func replanFailure(
        operation: String,
        classification: String,
        message: String
    ) -> PlaybackV3Failure? {
        switch operation {
        case PlaybackProtocolV3.ReplanOperation.trackChange,
             PlaybackProtocolV3.ReplanOperation.qualityChange,
             // The server rejects an `output_change` that carries a failure:
             // "output_change must not include failure".
             PlaybackProtocolV3.ReplanOperation.outputChange,
             PlaybackProtocolV3.ReplanOperation.seekReanchor:
            return nil
        default:
            return PlaybackV3Failure(
                classification: classification,
                message: String(message.prefix(512)),
                decoderName: nil
            )
        }
    }

    /// Reanchors must retain the frozen recipe. Other replans distinguish an
    /// omitted override from explicit Off (-1), including audio-only changes.
    static func subtitleForProtocolV3Replan(
        plan: PlaybackV3Plan,
        operation: String,
        classification: String,
        subtitleTrackIndex: Int?
    ) -> PlaybackV3TrackIdentity? {
        if operation == PlaybackProtocolV3.ReplanOperation.seekReanchor {
            return plan.selectedTracks.subtitle
        }
        guard classification == "subtitle_track_changed" || subtitleTrackIndex != nil else {
            return plan.selectedTracks.subtitle
        }
        guard let index = subtitleTrackIndex, index >= 0 else { return nil }
        return PlaybackV3TrackIdentity(
            id: "file:\(plan.effectiveMediaFileId):subtitle:\(index)", index: index
        )
    }

    func replanProtocolV3(
        watchDetail: WatchDetail,
        position: Double,
        classification: String,
        message: String,
        operation: String? = nil,
        qualityPreference: String? = nil,
        autoBandwidthCapKbps: Int? = nil,
        qualityAxes: AppleQualityAxes? = nil,
        audioTrackIndex: Int? = nil,
        subtitleTrackIndex: Int? = nil,
        // Set by a subtitle switch the player can survive: the current plan
        // keeps playing if the server refuses the new track.
        keepsSessionOnSubtitleRefusal: Bool = false,
        outputRouteSnapshot: ApplePlaybackV3CapabilitySnapshot? = nil,
        bufferingQualityMode: BufferingQualityMode,
        bandwidthEstimateKbps: Int? = nil,
        bandwidthEstimateSource: String? = nil,
        learnedLimit: String? = nil,
        observedThroughputKbps: Int? = nil,
        // Nil sends the transport of the plan being replaced: what a
        // recovery, a reconnect, a seek and the buffering control ask for. A
        // replan the viewer asked for passes `.advisedNow`.
        mediaTransport: PlaybackTransportChoice? = nil
    ) async throws -> PreparedPlayback? {
        guard var active = activeProtocolV3,
              let currentSessionId = sessionId,
              let authority else {
            return nil
        }
        // Resolved after the guard because the intent mapping depends on what
        // the server advertised for this attempt.
        let operation = operation ?? Self.replanOperation(
            forClassification: classification,
            serverFeatures: active.serverFeatures
        )
        let expectedAttempt = ProtocolV3AttemptIdentity(active)
        guard active.attemptCount < 8 else {
            throw await failReplan(
                active: active,
                sessionId: currentSessionId,
                reason: "attempt_limit_reached",
                message: "Playback recovery exhausted the protocol V3 route ladder.", // i18n-ignore: English data: logged or sent to the server (D44)
                displayMessage: AppLanguage.string(.playerErrorRouteLadderExhausted)
            )
        }

        if classification == "output_route_changed" {
            active.snapshot = active.snapshot.updatingOutput(
                from: outputRouteSnapshot ?? ApplePlaybackV3Capabilities.snapshot()
            )
            cmpLog("[CMP-OUTPUT] phase=route_change \(active.snapshot.outputDiagnosticsLogFields)")
        }

        let isIntent = operation == PlaybackProtocolV3.ReplanOperation.trackChange
            || operation == PlaybackProtocolV3.ReplanOperation.qualityChange
            || operation == PlaybackProtocolV3.ReplanOperation.outputChange
        let invalidatesIntent = isIntent || classification == "output_route_changed"
        let isSeekReanchor = operation == PlaybackProtocolV3.ReplanOperation.seekReanchor
        if isSeekReanchor,
           !active.serverFeatures.contains(PlaybackProtocolV3.seekReanchorFeature) {
            return nil
        }
        let attemptedKeys = isSeekReanchor
            ? active.attemptedPlanKeys
            : invalidatesIntent
            ? []
            : Array(Set(active.attemptedPlanKeys + [active.planAttemptKey])).sorted()
        let selectedFileId = active.plan.effectiveMediaFileId
        let selectedAudio = (isSeekReanchor ? nil : audioTrackIndex).flatMap { index in
            guard index >= 0 else { return nil }
            return PlaybackV3TrackIdentity(
                id: protocolV3TrackId(fileId: selectedFileId, kind: "audio", index: index),
                index: index
            )
        } ?? active.plan.selectedTracks.audio
        let selectedSubtitle = Self.subtitleForProtocolV3Replan(
            plan: active.plan, operation: operation, classification: classification,
            subtitleTrackIndex: subtitleTrackIndex
        )
        let selectedTracks = PlaybackV3SelectedTracks(audio: selectedAudio, subtitle: selectedSubtitle)
        let normalizedPosition = position.isFinite ? max(0, position) : 0
        // A settings pair (the connection changed) is sent exactly; a quality
        // id (the viewer's pick) is resolved against this plan's rungs.
        let qualitySelection = qualityAxes.map(ApplePlaybackQuality.protocolV3Selection(axes:))
            ?? qualityPreference.map {
                ApplePlaybackQuality.protocolV3Selection(
                    requestedQualityId: $0,
                    availableQualities: active.plan.availableQualities,
                    autoBandwidthCapKbps: autoBandwidthCapKbps
                )
            }
        let requestedClientQualityId = qualitySelection?.clientQualityId
            ?? active.clientQualityId
        let requestedUsesServerQualityPreference = qualitySelection?.isServerOwned
            ?? active.usesServerQualityPreference
        let requestedQualityPreference = qualitySelection?.serverPreference
            ?? (requestedUsesServerQualityPreference
                ? requestedClientQualityId
                : Self.protocolV3QualityPreference(requestedClientQualityId))
        let requestedBandwidthCapKbps: Int?
        if let qualitySelection {
            requestedBandwidthCapKbps = qualitySelection.bandwidthCapKbps
        } else {
            requestedBandwidthCapKbps = active.bandwidthCapKbps
        }
        let eventName = isSeekReanchor
            ? "seek_reanchor_requested"
            : (invalidatesIntent ? "plan_invalidated" : "plan_failed")
        #if os(iOS) || os(tvOS)
        // The server-side route event below is the authoritative record, but
        // it only exists if the report POST succeeds and it lands in the
        // server's telemetry, not the user's bundle. This is the client-side
        // counterpart: a replan is a route change the user experiences as a
        // reload, so the bundle needs to show that one happened, why, and
        // where in the timeline — without the free-text `message`, which is
        // user-facing prose the classification already summarises.
        DiagTrace.breadcrumb(
            .essential,
            category: .playback,
            tag: "PlaybackSession",
            message: "protocol v3 replan requested", // i18n-ignore: English data: logged or sent to the server (D44)
            attrs: [
                "session_id": .string(currentSessionId),
                "reason": .string(classification),
                "play_method": .string(active.plan.delivery),
                "position_ms": .int(Self.diagnosticsPositionMilliseconds(normalizedPosition)),
            ]
        )
        #endif
        // Telemetry is best-effort and must not hold the route transition on
        // a separate HTTP round-trip. The immutable prior-attempt identity is
        // captured here so a later replan cannot change what the event names.
        let eventActive = active
        Task {
            await emitProtocolV3Event(
                active: eventActive,
                sessionId: currentSessionId,
                event: eventName,
                classification: classification,
                fallbackReason: nil,
                diagnostics: ["error_cause": String(message.prefix(512))]
            )
        }
        guard isCurrentProtocolV3Attempt(expectedAttempt, sessionId: currentSessionId) else {
            throw CancellationError()
        }
        // Read when the body is about to be encoded, not earlier.
        let transport = await DirectConnections.shared.transportAdvice(
            for: authority.owner,
            // A Direct plan with no route never ran: it is replaced on the
            // regular path.
            choice: mediaTransport ?? .recovery(
                planID: active.plan.planId, current: active.route == nil ? .regular : active.plan.transport))
        guard transport != .stop else { throw DirectOnlyUnavailable() }
        guard isCurrentProtocolV3Attempt(expectedAttempt, sessionId: currentSessionId) else {
            throw CancellationError()
        }
        let carriesEstimate = PlaybackMediaTransport.carriesEstimate(
            on: transport.mediaTransport, source: bandwidthEstimateSource)

        // A replan that lists client features replaces the session's stored
        // list, so it repeats the start's. The buffering feature follows the
        // latest decision's server_features.
        let buffering = PlaybackV3BufferingQualityRequest(
            // Sticky: a replan may neither add nor drop the negotiated origin
            // token, so it repeats the attempt's captured state verbatim.
            baseFeatures: ApplePlaybackV3Capabilities.startFeatures(
                authorizedMediaOrigins: active.negotiatedAuthorizedMediaOrigins,
                subtitleRenditionsAll: active.negotiatedSubtitleRenditionsAll,
                forReceiver: active.snapshot.isForReceiver,
                receiverSubtitles: active.snapshot.carriesReceiverSubtitles
            ),
            serverAdvertisesFeature: active.serverFeatures.contains(PlaybackProtocolV3.bufferingQualityFeature),
            mode: bufferingQualityMode,
            bandwidthEstimateKbps: carriesEstimate ? bandwidthEstimateKbps : nil,
            bandwidthEstimateSource: carriesEstimate ? bandwidthEstimateSource : nil,
            learnedLimit: learnedLimit,
            observedThroughputKbps: observedThroughputKbps
        )
        let request = PlaybackV3ReplanRequest(
            protocolVersion: PlaybackProtocolV3.version,
            clientFeatures: buffering.clientFeatures,
            operation: operation,
            playbackAttemptId: active.playbackAttemptId,
            replanRequestId: "apple-replan:\(UUID().uuidString.lowercased())",
            failedPlanId: active.plan.planId,
            planAttemptId: active.planAttemptId,
            planAttemptKey: active.planAttemptKey,
            attemptedPlanKeys: attemptedKeys,
            attemptCount: invalidatesIntent ? 1 : active.attemptCount,
            qualityPreference: requestedQualityPreference,
            positionSeconds: normalizedPosition,
            metered: false,
            bandwidthEstimateKbps: buffering.bandwidthEstimateKbps,
            bandwidthCapKbps: requestedBandwidthCapKbps,
            selectedTracks: selectedTracks,
            failure: Self.replanFailure(
                operation: operation,
                classification: classification,
                message: message
            ),
            // Local subtitle rendering does not change the frozen video
            // recipe. Its current track is carried in selectedTracks above.
            localMutations: [],
            clientCapabilities: active.snapshot.capabilities,
            clientPlaybackContext: active.snapshot.context,
            bandwidthEstimateSource: buffering.bandwidthEstimateSource,
            learnedLimit: buffering.learnedLimit,
            observedThroughputKbps: buffering.observedThroughputKbps,
            mediaTransport: transport.mediaTransport?.rawValue
        )
        let response = try await PlaybackV2SessionAuthority.resendingWhenEnrollmentUnreadable(
            namesTransport: request.mediaTransport != nil
        ) {
            try await SiloAPI.shared.apiV2Client.replanPlayback(
                sessionID: currentSessionId,
                request,
                installationID: authority.installationID,
                auth: authority.owner
            )
        }
        guard isCurrentProtocolV3Attempt(expectedAttempt, sessionId: currentSessionId) else {
            stopStaleSession(Self.allocatedSessionId(in: response), replacing: currentSessionId,
                             authority: authority)
            throw CancellationError()
        }
        switch response.validatedForApple() {
        case .terminal(let terminal):
            if keepsSessionOnSubtitleRefusal,
               Self.isSubtitleSwitchRefusal(operation: operation, reason: terminal.reason) {
                // A refused track ends only the switch. The server kept the
                // session as it was, and `activeProtocolV3` was never
                // updated, so the current plan's attempt state still holds.
                throw PlaybackV3SubtitleRefusal(reason: terminal.reason, message: terminal.message)
            }
            await emitProtocolV3Terminal(
                active: active,
                sessionId: currentSessionId,
                reason: terminal.reason,
                message: terminal.message
            )
            throw Self.terminalFailure(terminal, onChannel: active.onChannel, versions: watchDetail.versions)
        case .incompatible(let allocatedSessionId):
            throw await failReplan(
                active: active,
                sessionId: currentSessionId,
                reason: "invalid_replan",
                message: "The server returned an incompatible protocol V3 replacement plan.", // i18n-ignore: English data: logged or sent to the server (D44)
                displayMessage: AppLanguage.string(.playerErrorIncompatibleReplacementPlan),
                retiring: allocatedSessionId.map { (sessionId: $0, reason: "incompatible_replan_response") }
            )
        case .playable(let serverPlan, let nextSessionId):
            if playsChannel { channelSessions.add(nextSessionId) }
            if let fixedFileId = active.fixedMediaFileId, serverPlan.effectiveMediaFileId != fixedFileId {
                let failure = Self.fixedSourceFailure()
                throw await failReplan(
                    active: active,
                    sessionId: currentSessionId,
                    reason: failure.reason,
                    message: failure.message,
                    displayMessage: failure.displayMessage,
                    retiring: (sessionId: nextSessionId, reason: "room_source_changed")
                )
            }
            guard active.snapshot.isForReceiver || response.serverFeatures.contains(
                PlaybackProtocolV3.headerAuthenticatedMediaFeature
            ) else {
                throw await failReplan(
                    active: active,
                    sessionId: currentSessionId,
                    reason: "server_upgrade_required",
                    message: "The server did not preserve authenticated media transport during replanning.", // i18n-ignore: English data: logged or sent to the server (D44)
                    displayMessage: AppLanguage.string(.playerErrorReplanUnauthenticatedTransport),
                    retiring: (sessionId: nextSessionId, reason: "replan_without_header_authenticated_media")
                )
            }
            do {
                try ApplePlaybackV3PlanAdapter.validate(serverPlan)
            } catch {
                await failReplan(
                    active: active,
                    sessionId: currentSessionId,
                    reason: "invalid_replan",
                    message: error.localizedDescription,
                    retiring: (sessionId: nextSessionId, reason: "unexecutable_replan_plan")
                )
                throw error
            }
            let nextKey = serverPlan.planAttemptKey
            guard isSeekReanchor || !Self.isReplanLoop(
                nextKey, attemptedKeys: attemptedKeys, failedKey: active.planAttemptKey,
                movesPath: !invalidatesIntent && Self.movesPath(
                    failed: active.plan.transport, requested: transport.mediaTransport,
                    answered: serverPlan.transport)
            ) else {
                throw await failReplan(
                    active: active,
                    sessionId: currentSessionId,
                    reason: "replan_loop_detected",
                    message: "The server returned a protocol V3 plan that already failed on this output route.", // i18n-ignore: English data: logged or sent to the server (D44)
                    displayMessage: AppLanguage.string(.playerErrorReplanLoop),
                    retiring: (sessionId: nextSessionId, reason: "replan_loop_detected")
                )
            }
            guard let selectedVersion = watchDetail.versions.first(where: {
                $0.fileId == serverPlan.effectiveMediaFileId
            }) else {
                throw await failReplan(
                    active: active,
                    sessionId: currentSessionId,
                    reason: "effective_file_unavailable",
                    message: "The replacement plan selected an unavailable media version.", // i18n-ignore: English data: logged or sent to the server (D44)
                    displayMessage: AppLanguage.string(.playerErrorReplacementVersionUnavailable),
                    retiring: (sessionId: nextSessionId, reason: "replan_effective_file_unavailable")
                )
            }
            // Opened last, once nothing else can refuse the plan: opening it
            // ends the open of the plan it replaces. A Direct plan the direct
            // path cannot carry still becomes the session's plan, with no
            // route, and the player replans it onto the regular path.
            let nextPlan: PlaybackV3Plan
            let nextRoute: PlaybackPlanRoute?
            var directPlanNotRunnable = false
            do {
                (nextPlan, nextRoute) = try await Self.openPlan(
                    serverPlan, raw: response.rawPlaybackPlan, owner: authority.owner)
            } catch let error as DirectOnlyUnavailable {
                // The session's plan is now one this device may not play.
                stopStaleSession(nextSessionId, replacing: currentSessionId,
                                 authority: authority, reason: "direct_only_unavailable")
                throw error
            } catch is CancellationError {
                stopStaleSession(nextSessionId, replacing: currentSessionId,
                                 authority: authority, reason: "cancelled_replan")
                throw CancellationError()
            } catch {
                (nextPlan, nextRoute, directPlanNotRunnable) = (serverPlan, nil, true)
            }
            guard isCurrentProtocolV3Attempt(expectedAttempt, sessionId: currentSessionId) else {
                await closeRoute(nextRoute)
                stopStaleSession(nextSessionId, replacing: currentSessionId, authority: authority)
                throw CancellationError()
            }
            let nextSession = ApplePlaybackV3PlanAdapter.playbackSession(
                plan: nextPlan,
                sessionId: nextSessionId,
                selectedVersion: selectedVersion,
                serverFeatures: response.serverFeatures
            )
            if isSeekReanchor {
                guard nextSessionId == currentSessionId,
                      response.serverFeatures.contains(PlaybackProtocolV3.seekReanchorFeature),
                      nextKey == active.planAttemptKey,
                      nextPlan.delivery == active.plan.delivery,
                      nextPlan.effectiveRecipe == active.plan.effectiveRecipe,
                      nextPlan.selectedTracks == active.plan.selectedTracks,
                      nextPlan.transformations == active.plan.transformations,
                      nextPlan.appliedQuirks == active.plan.appliedQuirks,
                      nextPlan.runtimeCorrections == active.plan.runtimeCorrections else {
                    await closeRoute(nextRoute)
                    throw await failReplan(
                        active: active,
                        sessionId: currentSessionId,
                        reason: "invalid_seek_reanchor_response",
                        message: "The server changed the route or playback intent during a V3 seek re-anchor.", // i18n-ignore: English data: logged or sent to the server (D44)
                        displayMessage: AppLanguage.string(.playerErrorSeekReanchorChanged)
                    )
                }
            } else {
                active.planAttemptId = "apple-plan:\(UUID().uuidString.lowercased())"
                active.planAttemptKey = nextKey
                active.attemptedPlanKeys = attemptedKeys + [nextKey]
                active.attemptCount = invalidatesIntent ? 1 : active.attemptCount + 1
            }
            active.serverFeatures = response.serverFeatures
            active.plan = nextPlan
            // The replaced plan's route is closed when this transition
            // commits, or kept when it is rolled back.
            active.route = nextRoute
            active.rawPlan = response.rawPlaybackPlan
            active.clientQualityId = requestedClientQualityId
            active.usesServerQualityPreference = requestedUsesServerQualityPreference
            active.bandwidthCapKbps = requestedBandwidthCapKbps
            stageProtocolV3Transition(
                candidateSessionId: nextSessionId,
                candidatePlanId: nextPlan.planId,
                commitEvent: isSeekReanchor ? "seek_reanchored" : nil,
                // §7.5 spells the seek target `target_source_position_seconds`;
                // the server drops diagnostics keys outside its allowlist.
                commitDiagnostics: isSeekReanchor
                    ? ["target_source_position_seconds": String(normalizedPosition)]
                    : [:]
            )
            activeProtocolV3 = active
            adoptSession(nextSession)
            let preparedV3 = PreparedPlaybackV3(
                playbackAttemptId: active.playbackAttemptId,
                planAttemptId: active.planAttemptId,
                planAttemptKey: active.planAttemptKey,
                outputContextId: active.snapshot.outputContextId,
                serverFeatures: active.serverFeatures,
                negotiatedAuthorizedMediaOrigins: active.negotiatedAuthorizedMediaOrigins,
                plan: nextPlan,
                route: active.route,
                directPlanNotRunnable: directPlanNotRunnable,
                requestedTransport: transport.mediaTransport,
                isForReceiver: active.snapshot.isForReceiver,
                carriesReceiverSubtitles: active.snapshot.carriesReceiverSubtitles
            )
            return PreparedPlayback(
                watchDetail: watchDetail,
                selectedVersion: selectedVersion,
                session: nextSession,
                activeQualityId: ApplePlaybackQuality.protocolV3QualityId(requestedClientQualityId),
                protocolV3: preparedV3
            )
        }
    }

    /// Ends a replan at a dead end: retires `retiring` when it names a session
    /// other than the current one, reports the terminal route event, and
    /// returns `replanDeadEnd(reason:message:)` for the caller to throw.
    @discardableResult
    private func failReplan(
        active: ActiveProtocolV3,
        sessionId currentSessionId: String,
        reason: String,
        message: String,
        displayMessage: String? = nil,
        retiring abandoned: (sessionId: String, reason: String)? = nil
    ) async -> PlaybackV3TerminalFailure {
        if let abandoned, abandoned.sessionId != currentSessionId {
            await retireAbandonedSession(abandoned.sessionId, reason: abandoned.reason)
        }
        await emitProtocolV3Terminal(
            active: active,
            sessionId: currentSessionId,
            reason: reason,
            message: message
        )
        return Self.replanDeadEnd(reason: reason, message: message, displayMessage: displayMessage)
    }

    /// The failure for a replan dead end. An exhausted attempt ladder, a
    /// replan loop or an unusable replacement plan belongs to this session's
    /// recovery and stays retryable: Retry starts a fresh session with a
    /// fresh ladder. A refusal the start path makes too
    /// (`replanRefusalsThatFailAFreshStart`) is not, because a fresh session
    /// would fail the same way.
    nonisolated static func replanDeadEnd(
        reason: String, message: String, displayMessage: String? = nil
    ) -> PlaybackV3TerminalFailure {
        PlaybackV3TerminalFailure(
            reason: reason,
            message: message,
            retryable: !replanRefusalsThatFailAFreshStart.contains(reason),
            displayMessage: displayMessage
        )
    }

    /// Terminal reasons the server's subtitle policy gives when it has no
    /// route for the requested track (`subtitle_policy_v3.go`).
    nonisolated static let subtitleRefusalReasons: Set<String> = [
        "subtitle_codec_unsupported",
        "subtitle_conversion_unsupported",
        "subtitle_burn_in_source_unsupported",
        "subtitle_track_unavailable",
        "subtitle_track_invalid",
    ]

    /// Whether a terminal answer refused only a track change's subtitle,
    /// rather than the route the session plays on.
    nonisolated static func isSubtitleSwitchRefusal(operation: String, reason: String) -> Bool {
        operation == PlaybackProtocolV3.ReplanOperation.trackChange
            && subtitleRefusalReasons.contains(reason)
    }

    /// Replan dead ends that `stageProtocolV3Start` refuses with
    /// `retryable: false` as well: a server that drops authenticated media
    /// transport, and a Watch Party whose fixed media version is gone.
    nonisolated static let replanRefusalsThatFailAFreshStart: Set<String> = [
        "server_upgrade_required",
        fixedSourceFailure().reason,
    ]

    func reportProtocolV3FirstFrame(
        planId expectedPlanId: String,
        sessionId expectedSessionId: String,
        milliseconds: Int?
    ) async {
        guard let active = activeProtocolV3,
              let sessionId,
              sessionId == expectedSessionId,
              active.plan.planId == expectedPlanId else { return }
        guard protocolV3FirstFramePlanIds.insert(active.plan.planId).inserted else { return }
        var diagnostics: [String: String] = [:]
        if let milliseconds { diagnostics["first_frame_ms"] = String(max(0, milliseconds)) }
        await emitProtocolV3Event(
            active: active,
            sessionId: sessionId,
            event: "first_frame",
            classification: nil,
            fallbackReason: nil,
            diagnostics: diagnostics
        )
    }

    /// The `plan_summary` event for the plan `prepared` describes. Built from
    /// that plan rather than the active one: a summary is sent as its plan is
    /// replaced, so the bridge may already hold the next.
    nonisolated static func planSummaryRouteEvent(
        _ summary: BufferingQualityController.PlanSummary,
        for prepared: PreparedPlaybackV3,
        sessionId: String
    ) -> PlaybackV3RouteEvent {
        PlaybackV3RouteEvent(
            protocolVersion: PlaybackProtocolV3.version,
            playbackAttemptId: prepared.playbackAttemptId,
            sessionId: sessionId,
            planId: prepared.plan.planId,
            planAttemptId: prepared.planAttemptId,
            planAttemptKey: prepared.planAttemptKey,
            event: PlaybackProtocolV3.RouteEvent.planSummary,
            failureClassification: nil,
            fallbackReason: nil,
            appliedQuirkIds: prepared.plan.appliedQuirks.map(\.id),
            quirkRegistryRevision: prepared.plan.appliedQuirks.first?.registryRevision,
            outputContextId: prepared.outputContextId,
            diagnostics: summary.routeEventDiagnostics
        )
    }

    /// `summary` for `prepared`'s plan as the device keeps and sends it, and
    /// the session owner that sends it. Nil when the server does not
    /// advertise `playback_plan_summary_v1`.
    func protocolV3PlanSummaryEntry(
        _ summary: BufferingQualityController.PlanSummary,
        for prepared: PreparedPlaybackV3,
        sessionId: String,
        eventId: String,
        planStartedAt: Date
    ) -> (entry: PlanSummaryJournal.Entry, owner: CapturedOrdinaryRequestAuth)? {
        guard prepared.advertisesPlanSummary, let authority, let profileId = authority.owner.profileId else {
            return nil
        }
        let entry = PlanSummaryJournal.Entry(
            eventId: eventId,
            installationID: authority.installationID,
            serverId: authority.owner.account.serverId,
            profileId: profileId,
            planStartedAt: planStartedAt,
            event: Self.planSummaryRouteEvent(summary, for: prepared, sessionId: sessionId)
        )
        return (entry, authority.owner)
    }

    private func emitProtocolV3Event(
        active: ActiveProtocolV3,
        sessionId: String,
        event: String,
        classification: String?,
        fallbackReason: String?,
        diagnostics: [String: String]
    ) async {
        let event = PlaybackV3RouteEvent(
            protocolVersion: PlaybackProtocolV3.version,
            playbackAttemptId: active.playbackAttemptId,
            sessionId: sessionId,
            planId: active.plan.planId,
            planAttemptId: active.planAttemptId,
            planAttemptKey: active.planAttemptKey,
            event: event,
            failureClassification: classification,
            fallbackReason: fallbackReason,
            appliedQuirkIds: active.plan.appliedQuirks.map(\.id),
            quirkRegistryRevision: active.plan.appliedQuirks.first?.registryRevision,
            outputContextId: active.snapshot.outputContextId,
            diagnostics: diagnostics
        )
        guard let authority else { return }
        do {
            try await authority.reportRouteEvent(event)
        } catch {
            logger.warning("Protocol V3 route event \(event.event, privacy: .public) failed: \(MediaLogRedactor.sanitize(error), privacy: .public)")
        }
    }

    private func emitProtocolV3Terminal(
        active: ActiveProtocolV3,
        sessionId: String,
        reason: String,
        message: String
    ) async {
        #if os(iOS) || os(tvOS)
        // Every route-ladder dead end funnels through here, so one breadcrumb
        // covers them all: attempt limit, replan loop, invalid plan, missing
        // effective file. `reason` is already a server-defined stable token,
        // which is exactly what the attribute wants — the prose `message` is
        // deliberately left out.
        DiagTrace.breadcrumb(
            .essential,
            level: .error,
            category: .playback,
            tag: "PlaybackSession",
            message: "protocol v3 route exhausted", // i18n-ignore: English data: logged or sent to the server (D44)
            attrs: [
                "session_id": .string(sessionId),
                "reason": .string(reason),
                "play_method": .string(active.plan.delivery),
            ]
        )
        #endif
        await emitProtocolV3Event(
            active: active,
            sessionId: sessionId,
            event: "terminal",
            classification: nil,
            fallbackReason: reason,
            diagnostics: ["error_cause": String(message.prefix(512))]
        )
    }

    /// A room that joins others loads ahead of them, which must not be past the
    /// end. It has to have something left to start. A move starts exactly where
    /// the other screen stopped.
    static func startPosition(_ position: Double, for start: SiloRemoteStart, in version: FileVersion, quality: String? = nil,
                              cap: Int? = nil, at now: Double = SiloRemoteClock.now) -> Double {
        guard let aim = start.aim else { return position }
        var bitrate = version.bitrate.map(Double.init)
        if let cap { bitrate = bitrate.map { min($0, Double(cap)) } }
        // On Auto the server converts what takes more than 80% of the line.
        if let speed = aim.speed, protocolV3QualityPreference(quality) == ApplePlaybackQuality.autoId {
            bitrate = bitrate.map { min($0, speed * 0.8) }
        }
        let position = aim.position(bitrate: bitrate, at: now)
        guard let duration = version.duration, duration > 0 else { return position }
        return min(position, max(0, duration - 5))
    }

    private func resolvedStartPosition(
        startFromBeginning: Bool,
        explicitResumePosition: Double?,
        storedResumePosition: Double?,
        watchDetail: WatchDetail,
        selectedVersion: FileVersion,
        allowNearEndResume: Bool
    ) -> Double? {
        if startFromBeginning {
            return 0
        }

        guard let candidatePosition = explicitResumePosition ?? storedResumePosition else {
            return nil
        }

        let durationHint = [watchDetail.userData?.durationSeconds, selectedVersion.duration]
            .compactMap { value -> Double? in
                guard let value, value.isFinite, value > 0 else { return nil }
                return value
            }
            .min()

        guard let durationHint else {
            return candidatePosition
        }

        if allowNearEndResume {
            guard candidatePosition >= durationHint else {
                return candidatePosition
            }
            let clampedPosition = max(0, durationHint - Self.pastEndResumeClampSeconds)
            logger.warning(
                "Resume position \(candidatePosition, privacy: .public) reached/passed duration hint \(durationHint, privacy: .public); clamping transient resume to \(clampedPosition, privacy: .public)"
            )
            return clampedPosition
        }

        let nearEndCutoff = max(0, durationHint - Self.nearEndResumeSuppressionSeconds)
        guard candidatePosition >= nearEndCutoff else {
            return candidatePosition
        }

        logger.info(
            "Suppressing resume position \(candidatePosition, privacy: .public) near duration hint \(durationHint, privacy: .public); restarting from beginning"
        )
        return 0
    }

    // MARK: - Progress Reporting

    /// Counts consecutive `reportProgress` failures since the last success.
    /// Logged for triage; past a threshold the session is logged once as
    /// possibly stale on the server.
    private var consecutiveProgressFailures = 0
    private var emittedOrphanedSessionWarning = false
    private static let orphanedSessionLogThreshold = 3

    @discardableResult
    func reportProgress(position: Double, isPaused: Bool) async -> PlaybackProgressReportResult {
        guard let sid = sessionId, let authority else { return .transientFailure }
        guard position.isFinite, position >= 0 else { return .transientFailure }

        do {
            // The sequence is drawn before the await, so samples of one
            // session stay ordered however this actor interleaves; a sample
            // that arrives after a newer one is answered with stale_sample.
            let sample = try PlaybackSequencedSample(
                sequence: progressSequence.next(for: sid), position: position, isPaused: isPaused
            )
            try await authority.reportProgress(sample, for: sid)
            consecutiveProgressFailures = 0
            emittedOrphanedSessionWarning = false
            return .success
        } catch {
            consecutiveProgressFailures += 1
            logger.warning(
                "reportProgress failed for session \(sid, privacy: .public) (consecutive=\(self.consecutiveProgressFailures)): \(MediaLogRedactor.sanitize(error), privacy: .public)"
            )
            if let reason = Self.serverEndReason(error) {
                logger.notice(
                    "playback session \(sid, privacy: .public) was ended by the server (\(String(describing: reason), privacy: .public)); leaving playback"
                )
                return .sessionEnded(reason)
            }
            if Self.isPlaybackSessionMissing(error) {
                emittedOrphanedSessionWarning = true
                logger.error(
                    "playback session \(sid, privacy: .public) no longer exists on server; renewal required"
                )
                return .missingSession
            }
            if consecutiveProgressFailures >= Self.orphanedSessionLogThreshold,
               !emittedOrphanedSessionWarning {
                emittedOrphanedSessionWarning = true
                logger.error(
                    "playback session \(sid, privacy: .public) progress reporting has failed \(self.consecutiveProgressFailures) consecutive times; server-side session may be stale"
                )
            }
            return .transientFailure
        }
    }

    func syncProgress(
        contentId: String,
        position: Double,
        duration: Double,
        forceOverwrite: Bool
    ) async -> Bool {
        guard let item = SyncProgressItem(
            mediaItemId: contentId,
            position: position,
            duration: duration,
            forceOverwrite: forceOverwrite
        ) else { return false }
        // Sent once: `syncProgress` is non_retryable, so an unanswered write
        // is reported as a failure and never re-sent.
        let outcome = await SiloAPI.shared.apiV2Client.syncProgress([item])
        if let failure = outcome.failureSummary {
            logger.warning(
                "syncProgress failed for \(contentId, privacy: .public) at \(position, privacy: .public): \(failure, privacy: .public)"
            )
        }
        return outcome.allSucceeded
    }

    // MARK: - Stop Session

    /// Clamps a playback position in seconds to a non-negative whole-millisecond
    /// count suitable for the `playback.position_ms` diagnostics attribute.
    /// Non-finite and negative inputs collapse to zero, matching how the rest of
    /// this type treats an unusable position.
    static func diagnosticsPositionMilliseconds(_ position: Double) -> Int {
        let seconds = position.isFinite ? max(0, position) : 0
        let milliseconds = (seconds * 1000).rounded()
        guard milliseconds < Double(Int.max) else { return Int.max }
        return Int(milliseconds)
    }

    /// Retires the active server session exactly once.
    ///
    /// This actor is reentrant at every `await` below, and there are three of
    /// them (route event, final progress, DELETE). Reading `sessionId` and only
    /// clearing it after those awaits let a second caller — teardown racing an
    /// autoplay transition — claim the same id and send a duplicate final
    /// progress report and a duplicate DELETE. Claiming the id and clearing all
    /// session-scoped state up front makes the loser a no-op. It also stops the
    /// late clears from wiping a *new* session adopted while these awaits were
    /// still in flight.
    func stopSession(position: Double, isPaused: Bool) async {
        guard let sid = sessionId else {
            // A channel change can arrive before the POST has returned an ID.
            try? await waitForChannelCleanup()
            return
        }
        let stoppingProtocolV3 = activeProtocolV3
        let stoppingAuthority = authority
        let supersededSessionId = pendingProtocolV3Transition?.priorSessionId
        // The final position rides on the stop as the session's last sample.
        let finalSample = position.isFinite && position >= 0
            ? try? PlaybackSequencedSample(sequence: progressSequence.next(for: sid), position: position, isPaused: isPaused)
            : nil
        progressSequence.forget(sid)

        // Playback of the session's plan ends here, and so does its open.
        forgetRoute(stoppingProtocolV3?.route)
        forgetRoute(pendingProtocolV3Transition?.priorProtocolV3?.route, unless: stoppingProtocolV3?.route)
        sessionId = nil
        currentSession = nil
        activeProtocolV3 = nil
        pendingProtocolV3Transition = nil
        protocolV3FirstFramePlanIds.removeAll()
        consecutiveProgressFailures = 0
        emittedOrphanedSessionWarning = false

        if let supersededSessionId, supersededSessionId != sid {
            stopStaleSession(supersededSessionId)
        }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .playback,
            tag: "PlaybackSession",
            message: "playback session stopped", // i18n-ignore: English data: logged or sent to the server (D44)
            attrs: [
                "session_id": .string(sid),
                // The attribute registry has no float type, so playback
                // position is reported in whole milliseconds.
                "position_ms": .int(Self.diagnosticsPositionMilliseconds(position)),
            ]
        )
        #endif

        // The event below can outlast the login.
        await stoppingAuthority?.keepNewestLogin()
        if let active = stoppingProtocolV3 {
            await emitProtocolV3Event(
                active: active,
                sessionId: sid,
                event: "stopped",
                classification: nil,
                fallbackReason: nil,
                diagnostics: [
                    "target_source_position_seconds":
                        String(position.isFinite ? max(0, position) : 0),
                ]
            )
        }

        do {
            guard let stoppingAuthority else { throw HTTPError.requestIdentityChanged }
            try await stoppingAuthority.stop(sid, finalSample: finalSample)
            lastConfirmedStop = sid
            channelSessions.end(sid)
            resolveRemoteStop(sid, confirmed: true)
        } catch {
            stopChannelSessionAgain(sid, authority: stoppingAuthority, after: error, api: SiloAPI.shared.apiV2Client)
            resolveRemoteStop(sid, confirmed: false)
            // Best-effort delete; the server times out idle sessions on its
            // own, but a missed delete extends the grace period. Log so
            // accumulated failures are observable rather than silent.
            logger.error(
                "stop-session DELETE failed for \(sid, privacy: .public); server-side session may linger until idle timeout: \(MediaLogRedactor.sanitize(error), privacy: .public)"
            )
        }

        #if os(tvOS)
        // Nudge the Top Shelf to re-fetch now that progress has advanced.
        TVTopShelfContentProvider.topShelfContentDidChange()
        #endif
    }

    private(set) var lastConfirmedStop: String?

    // MARK: - Helpers

    /// Why the server ended the session for good, or nil when it did not.
    /// It answers 410 `playback_session_ended`, with a `reason`, once an
    /// administrator stopped a player that could not be told directly or
    /// playback made no progress for too long, and 410
    /// `playback_session_paused_timeout` once the session stayed paused past
    /// the server's limit. A fresh session would undo the stop or stall the
    /// same way, so the player leaves instead.
    static func serverEndReason(_ error: Error) -> PlaybackServerEndReason? {
        guard case APIv2Error.problem(let problem) = error, problem.status == 410 else { return nil }
        switch problem.identifier {
        case "playback_session_ended":
            switch problem.reason {
            case "admin": return .administrator
            case "no_progress": return .noProgress
            default: return .unspecified
            }
        case "playback_session_paused_timeout": return .pausedTimeout
        default: return nil
        }
    }

    /// Whether a session mutation failed because the session cannot be
    /// continued: the server answers 404 for a stopped, expired or unknown
    /// session, and 409 `installation_changed` once its playback installation
    /// changed, which ends every session of the old one. The player renews
    /// either way; the fresh start refreshes the capability.
    static func isPlaybackSessionMissing(_ error: Error) -> Bool {
        guard case APIv2Error.problem(let problem) = error else { return false }
        return problem.status == 404 || PlaybackV3CapabilityGate.isInstallationChanged(error)
    }

    private static func normalizedQualityPreference(_ quality: String?) -> String? {
        let normalized = ApplePlaybackQuality.normalizeStoredId(quality)
        return normalized == ApplePlaybackQuality.autoId ? nil : normalized
    }

    /// The quality a start asks for, as the client quality id (nil for Auto)
    /// and the bandwidth cap.
    ///
    /// An explicit override wins: the viewer's in-player pick, carried to a
    /// reload of the same title. Otherwise it is the saved pair for the
    /// connection (`settingsQuality`, the cellular pair on a metered one).
    /// Auto, as an override or as the saved resolution, keeps the saved cap.
    static func startQuality(
        preferredQualityOverride: String?,
        settingsQuality: AppleQualityAxes
    ) -> (preferredQuality: String?, bandwidthCapKbps: Int?) {
        let preferredQuality = preferredQualityOverride.map {
            ApplePlaybackQuality.protocolV3QualityId($0)
        } ?? normalizedQualityPreference(
            AppleQualityAxes.join(resolution: settingsQuality.resolution, bitrateKbps: settingsQuality.bitrateKbps)
        )
        let bandwidthCapKbps = AppleQualityAxes.resolvedBitrateCap(
            qualityOverride: preferredQualityOverride,
            fallbackBitrateKbps: settingsQuality.bitrateKbps
        )
        return (preferredQuality, bandwidthCapKbps)
    }

    /// The version a start plays and the quality it asks for.
    struct StartSelection {
        enum Source {
            /// The file the caller asked for, such as a version picked by hand.
            case requested
            /// Continue Watching's last-played file.
            case lastUsed
            /// Ranked from the versions by resolution.
            case ranked
        }

        let version: FileVersion
        let source: Source
        /// The viewer picked this version and it is the one starting. The
        /// attempt keeps it (`allow_alternate_versions` false) instead of
        /// letting the server play another, such as a lower one that fits
        /// Auto's budget.
        let keepsVersion: Bool
        /// The client quality id, nil for Auto.
        let qualityPreference: String?
        let bandwidthCapKbps: Int?
        /// The stored position belongs to another part of a multi-part
        /// title, as when Resume would not offer it on the later part last
        /// played and Auto returns to part 1. A start with no explicit
        /// position begins at 0 instead of falling back to it.
        let ignoresStoredPosition: Bool
    }

    /// Picks the start version: the requested file, else a channel's version
    /// for its slot, else on a resume the last-played one, else the detail
    /// page's Auto for the start quality (which for a resume whose file is
    /// gone stays in the last-played cut).
    ///
    /// The quality never comes from the version. `file_id` already pins the
    /// file and `allow_alternate_versions` governs fallback, so sending the
    /// file's resolution would only turn Auto into a fixed resolution that
    /// ignores the connection. It comes from `startQuality`: the override,
    /// else the saved pair for the connection.
    static func startSelection(
        versions: [FileVersion],
        requestedFileId: Int?,
        lastFileId: Int?,
        lastFileInProgress: Bool,
        lastEditionKey: String? = nil,
        variants: [PlaybackVariant]? = nil,
        prefersLastUsedVersion: Bool,
        pinsRequestedVersion: Bool = false,
        startsAtFirstPart: Bool,
        preferredQualityOverride: String?,
        settingsQuality: AppleQualityAxes,
        scheduledFileId: Int? = nil
    ) -> StartSelection {
        let quality = startQuality(
            preferredQualityOverride: preferredQualityOverride,
            settingsQuality: settingsQuality
        )
        var version: FileVersion
        let source: StartSelection.Source
        if let requestedFileId, let requested = versions.first(where: { $0.fileId == requestedFileId }) {
            version = requested
            source = .requested
        } else if let scheduledFileId, let picked = DetailVersionSelection.channelVersion(
            scheduledFileId: scheduledFileId, in: versions, variants: variants,
            preferredQualityId: quality.preferredQuality
        ) {
            version = picked
            source = .ranked
        } else if prefersLastUsedVersion,
                  let lastFileId,
                  let lastUsed = versions.first(where: { $0.fileId == lastFileId }) {
            version = lastUsed
            source = .lastUsed
        } else {
            // A start without a detail page (a home card, a deep link) picks
            // the way the page does: the last-played cut, then the best file
            // of it for the quality, so it never switches cuts.
            version = DetailVersionSelection.displayVersion(
                versions: versions,
                selectedFileId: nil,
                lastFileId: lastFileId,
                lastFileInProgress: lastFileInProgress,
                preferredQualityId: quality.preferredQuality,
                lastEditionKey: lastEditionKey,
                variants: variants
            ) ?? versions[0]
            source = .ranked
        }
        // A shuffle or a start from the beginning plays a multi-part item
        // from its first part, though Auto resumes a later part last played.
        if startsAtFirstPart,
           requestedFileId == nil,
           let firstPart = PlayerMultipartPolicy.firstPart(for: version, in: versions) {
            version = firstPart
        }
        return StartSelection(
            version: version,
            source: source,
            keepsVersion: pinsRequestedVersion && source == .requested,
            qualityPreference: quality.preferredQuality,
            bandwidthCapKbps: quality.bandwidthCapKbps,
            ignoresStoredPosition: !DetailVersionSelection.positionCarries(
                from: versions.first { $0.fileId == lastFileId },
                to: version
            )
        )
    }

    /// The `quality_preference` a V3 request sends. Settings ids reduce to
    /// their contract resolution; the legacy "original" is sent as "auto".
    static func protocolV3QualityPreference(_ quality: String?) -> String {
        let serverId = ApplePlaybackQuality.protocolV3QualityId(quality)
        if ApplePlaybackQuality.settingsOptions.contains(where: { $0.id == serverId }) {
            return AppleQualityAxes.split(serverId).resolution
        }
        return serverId
    }

    private func protocolV3TrackId(fileId: Int, kind: String, index: Int) -> String {
        "file:\(fileId):\(kind):\(index)"
    }

}
