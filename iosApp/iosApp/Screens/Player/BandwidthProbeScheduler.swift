import Foundation
import Network
import os

/// The network in use, as the bandwidth probe sees it.
struct BandwidthProbeNetwork: Equatable, Sendable {
    var isConnected: Bool
    /// `wifi`, `ethernet`, `cellular` or `other`, the contract's names. A VPN
    /// reports the interface it runs over.
    var transport: String
    var usesCellular: Bool
    /// Mobile data, a hotspot the system marks expensive, or Low Data Mode
    /// (``PlaybackNetworkPath/isMetered(usesCellular:isExpensive:isConstrained:)``):
    /// no probe runs, and no cached estimate is sent.
    var isMetered: Bool
    /// Which network a measurement describes: another interface, gateway or
    /// metering is another network.
    var key: String

    static let offline = BandwidthProbeNetwork(
        isConnected: false, transport: "other", usesCellular: false, isMetered: false, key: "none"
    )
}

extension BandwidthProbeNetwork {
    init(_ path: NWPath) {
        guard path.status == .satisfied else {
            self = .offline
            return
        }
        let transport = if path.usesInterfaceType(.wifi) {
            "wifi"
        } else if path.usesInterfaceType(.wiredEthernet) {
            "ethernet"
        } else if path.usesInterfaceType(.cellular) {
            "cellular"
        } else {
            "other"
        }
        let usesCellular = path.usesInterfaceType(.cellular)
        let isMetered = PlaybackNetworkPath.isMetered(path)
        // Cellular coming and going while on another network is the same
        // network, as for the local route.
        let interfaces = path.availableInterfaces
            .filter { transport == "cellular" || $0.type != .cellular }
            .map(\.name).sorted().joined(separator: ",")
        let gateways = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
        self.init(
            isConnected: true,
            transport: transport,
            usesCellular: usesCellular,
            isMetered: isMetered,
            key: "\(transport)|\(interfaces)|\(gateways)|\(path.isExpensive)|\(path.isConstrained)"
        )
    }
}

/// A connection speed reading for the network in use, from this device's own
/// test or the server's store for this device and connection.
struct BandwidthReading: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        /// A speed test, taken on `transport` (`wifi`, `ethernet`, `cellular`
        /// or `other`).
        case probe(transport: String)
        /// The throughput a plan's media requests received.
        case playbackSample
    }

    let kbps: Int
    /// The link is at least this fast: a quick test that reached its
    /// target, a result over the probe's ceiling, or a playback sample.
    let lowerBound: Bool
    let measuredAt: Date
    let source: Source
}

/// One test's measurement, as this device reports it to the server.
struct BandwidthMeasurement: Equatable, Sendable {
    let kbps: Int
    let lowerBound: Bool
    let bytes: Int
    let durationMs: Int
    /// `wifi`, `ethernet`, `cellular` or `other`, as reported to the server.
    let transport: String
    let measuredAt: Date
    /// The viewer ran it with **Test speed**. A manual result above the
    /// learned limit lifts it on the server.
    var manual = false

    var reading: BandwidthReading {
        BandwidthReading(kbps: kbps, lowerBound: lowerBound, measuredAt: measuredAt, source: .probe(transport: transport))
    }
}

/// The readings the server keeps for this device on the connection in use.
struct BandwidthStoredReadings: Equatable, Sendable {
    var probe: BandwidthReading?
    var playbackSample: BandwidthReading?
    var learnedLimitPresent: Bool = false
    var retestAfter: Date? = nil

    static let none = BandwidthStoredReadings()
}

/// The active server's speed test, from a fresh capability response.
struct BandwidthProbeTarget: Sendable {
    /// `bandwidth_probe_url`, resolved; a test adds its `size`.
    let url: URL
    /// `bandwidth_probe_target_kbps`: the rate a quick test has to prove.
    let targetKbps: Int?
    /// `bandwidth_probe_automatic`: false when the admin turned automatic
    /// tests off.
    let automatic: Bool
    /// `bandwidth_probe_max_age_seconds`: how long a reading stays current.
    let maxAge: TimeInterval
    let auth: CapturedOrdinaryRequestAuth

    var serverId: String { auth.account.serverId }
}

/// The server side of a test: its settings, the stored readings, the
/// download and the report.
protocol BandwidthProbeServer: Sendable {
    /// The active profile's speed test from a fresh capability response; nil
    /// when the server advertises none.
    func target() async throws -> BandwidthProbeTarget?
    /// What `GET /api/v2/playback/connection` keeps for this device on the
    /// connection in use now.
    func storedReadings() async throws -> BandwidthStoredReadings
    func measure(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult
    /// POSTs `measurement` with the `receipt` its download came with.
    func report(_ measurement: BandwidthMeasurement, receipt: String?,
                to target: BandwidthProbeTarget) async -> BandwidthReportResult
    /// Whether **Test speed** on `target` measures the direct path after the
    /// regular one: the account has a Direct connections client the server
    /// offers Direct to.
    func measuresDirect(_ target: BandwidthProbeTarget) async -> Bool
    /// Whether an automatic test on `target` measures both paths: a direct
    /// path is up, and nothing compared the two on `network` lately. With
    /// `waitsForPath`, a path still coming up is waited for.
    func needsRouteComparison(_ target: BandwidthProbeTarget, network: String, waitsForPath: Bool) async -> Bool
    /// Keeps what a test measured on both paths over `network`.
    func record(_ comparison: DirectRouteComparison, network: String, for target: BandwidthProbeTarget) async
    /// Downloads the test over the direct path. `.unavailable` when no
    /// direct path is ready; nothing is downloaded another way instead.
    func measureDirect(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult
    /// Tells the account's Direct connections client of a finished test.
    func record(_ reading: DirectSpeedTestReading, for target: BandwidthProbeTarget) async
}

/// A server without Direct connections measures one path and tells nobody.
extension BandwidthProbeServer {
    func measuresDirect(_ target: BandwidthProbeTarget) async -> Bool { false }
    func needsRouteComparison(_ target: BandwidthProbeTarget, network: String, waitsForPath: Bool) async -> Bool { false }
    func record(_ comparison: DirectRouteComparison, network: String, for target: BandwidthProbeTarget) async {}
    func measureDirect(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult {
        .unavailable(status: 0)
    }
    func record(_ reading: DirectSpeedTestReading, for target: BandwidthProbeTarget) async {}
}

/// What became of a reported measurement.
enum BandwidthReportResult: Equatable, Sendable {
    case stored
    /// The server answered and did not store it.
    case refused
    /// The request never got an answer.
    case failed
}

/// ``BandwidthProbeServer`` over `/api/v2`. Tests run only against a server
/// whose capability `features` carry `connection_speed_v1` and that names a
/// `bandwidth_probe_url`.
struct LiveBandwidthProbeServer: BandwidthProbeServer {
    /// Before the redesign a server sent no schedule settings: a reading
    /// lasted 7 days and automatic tests ran.
    static let fallbackMaxAge: TimeInterval = 7 * 24 * 60 * 60

    /// Opens the Direct gateway's URL for one test download of `bytes`. A
    /// test gives its own.
    var openDirectProbe: @Sendable (_ bytes: Int, CapturedOrdinaryRequestAuth) async throws -> URL = {
        try await DirectConnections.shared.openSpeedProbe(bytes: $0, for: $1)
    }
    /// The session configuration the direct path's download starts from,
    /// with the device's own proxy settings. A test gives its own.
    var directDownloadConfiguration: @Sendable () -> URLSessionConfiguration = {
        BandwidthProbeDownload.defaultConfiguration()
    }

    func target() async throws -> BandwidthProbeTarget? {
        guard let auth = await profileAuth() else { return nil }
        let capabilities: APIv2PlaybackCapabilities
        do {
            // Read afresh: the URL is on the origin the request arrived on,
            // which a local route can change, and the admin can change the
            // schedule.
            capabilities = try await SiloAPI.shared.apiV2Client.playbackCapabilities(auth: auth)
        } catch APIv2Error.serverUpdateRequired {
            return nil
        }
        guard capabilities.features.contains(PlaybackProtocolV3.connectionSpeedFeature),
              let advertised = capabilities.bandwidthProbeUrl, !advertised.isEmpty,
              let serverURL = URL(string: auth.account.serverURL),
              let url = URL(string: advertised, relativeTo: serverURL)?.absoluteURL else {
            return nil
        }
        return BandwidthProbeTarget(
            url: url,
            targetKbps: capabilities.bandwidthProbeTargetKbps,
            automatic: capabilities.bandwidthProbeAutomatic ?? true,
            maxAge: capabilities.bandwidthProbeMaxAgeSeconds.map(TimeInterval.init) ?? Self.fallbackMaxAge,
            auth: auth
        )
    }

    /// No profile is chosen yet, so nothing profile-scoped can be read.
    struct NoProfile: Error {}

    func storedReadings() async throws -> BandwidthStoredReadings {
        guard let auth = await profileAuth() else { throw NoProfile() }
        let connection = try await SiloAPI.shared.apiV2Client.playbackConnection(auth: auth)
        return BandwidthStoredReadings(
            probe: connection.probe.map {
                BandwidthReading(kbps: $0.kbps, lowerBound: $0.lowerBound, measuredAt: $0.measuredAt,
                                 source: .probe(transport: $0.transport))
            },
            playbackSample: connection.playbackSample.map {
                BandwidthReading(kbps: $0.kbps, lowerBound: true, measuredAt: $0.measuredAt, source: .playbackSample)
            },
            learnedLimitPresent: connection.learnedLimit != nil,
            retestAfter: connection.retestAfter
        )
    }

    func measure(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult {
        let download = BandwidthProbeDownload(mode: mode)
        // An account address that does not parse measures nothing.
        guard let serverURL = URL(string: target.auth.account.serverURL),
              let url = BandwidthProbe.downloadURL(target.url, serverURL: serverURL, bytes: download.requestedBytes) else {
            return .unavailable(status: 0)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        AppleDeviceIdentity.current.applyHeaders(to: &request)
        // The account's own credentials, refreshed when they have expired.
        request.allHTTPHeaderFields = try await SiloAPI.shared.http.mediaRequestHeaders(
            expectedAuth: target.auth,
            baseHeaders: request.allHTTPHeaderFields ?? [:]
        )
        return try await download.measure(request)
    }

    func report(_ measurement: BandwidthMeasurement, receipt: String?,
                to target: BandwidthProbeTarget) async -> BandwidthReportResult {
        do {
            try await SiloAPI.shared.apiV2Client.reportPlaybackBandwidthProbe(
                APIv2PlaybackBandwidthProbeResult(
                    kbps: measurement.kbps,
                    bytes: measurement.bytes,
                    durationMs: measurement.durationMs,
                    transport: measurement.transport,
                    lowerBound: measurement.lowerBound,
                    manual: measurement.manual,
                    connectionReceipt: receipt
                ),
                auth: target.auth
            )
            return .stored
        } catch {
            return Self.reportResult(for: error)
        }
    }

    func measuresDirect(_ target: BandwidthProbeTarget) async -> Bool {
        await DirectConnections.shared.measuresDirectSpeed(for: target.auth)
    }

    func needsRouteComparison(_ target: BandwidthProbeTarget, network: String, waitsForPath: Bool) async -> Bool {
        await DirectConnections.shared.needsRouteComparison(
            for: target.auth, network: network, waitsForPath: waitsForPath)
    }

    func record(_ comparison: DirectRouteComparison, network: String, for target: BandwidthProbeTarget) async {
        await DirectConnections.shared.record(comparison, network: network, for: target.auth)
    }

    func measureDirect(_ target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode) async throws -> BandwidthProbeResult {
        let download = BandwidthProbeDownload.overGateway(mode: mode, base: directDownloadConfiguration())
        let url: URL
        do {
            url = try await openDirectProbe(download.requestedBytes, target.auth)
        } catch is DirectSpeedTestUnavailable {
            return .unavailable(status: 0)
        }
        // The gateway sends the account's token and the device ID itself.
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        return try await download.measure(request)
    }

    func record(_ reading: DirectSpeedTestReading, for target: BandwidthProbeTarget) async {
        await DirectConnections.shared.record(reading, for: target.auth)
    }

    /// A report the server answered without storing it is refused, so the
    /// result is never kept or sent as an estimate. One that never got an
    /// answer (transport, cancellation, an owner that changed, or the
    /// pre-send v1 verdict) failed.
    static func reportResult(for error: Error) -> BandwidthReportResult {
        switch error {
        case PlaybackSequencedError.invalidResponse, HTTPError.http:
            return .refused
        case let error as APIv2Error:
            switch error {
            case .problem, .httpStatus: return .refused
            default: return .failed
            }
        default:
            return .failed
        }
    }

    /// The report and the connection read are profile-scoped, so both need a
    /// chosen profile.
    private func profileAuth() async -> CapturedOrdinaryRequestAuth? {
        guard let auth = await TokenStore.shared.captureOrdinaryRequestAuth(),
              let profileId = auth.profileId, !profileId.isEmpty else { return nil }
        return auth
    }
}

/// Who a check reads for: a signed-in server, the credentials it signed in
/// with, and the profile. A new sign-in, even to the same server, is another
/// session, and what the scheduler held for the last one is discarded.
struct BandwidthProbeSession: Equatable, Sendable {
    let serverId: String
    var credentialGeneration: UUID? = nil
    var profileId: String? = nil
}

/// Keeps the connection speed readings for the active server and network, for
/// playback starts (``freshEstimateKbps(forServer:overLocalRoute:)``) and
/// Settings (``probeReading``, ``runNow()``). One per app. The spec is the
/// server repo's `docs/design/2026-10-17-buffering-quality.md`, "Connection
/// speed test" > "When to test".
///
/// - **Check**: when a profile signs in, Silo returns to the foreground, or
///   the connection changes: another network, metering, or the local route
///   to this server coming or going. A check reads the server's speed-test
///   settings and its stored readings at once, so a playback start in the
///   first seconds can use a current probe. A failed read keeps prior
///   readings and runs no test. After ``startDelay``, if automatic tests are
///   on and no current reading proves the link, a look reads again and runs
///   a quick test.
/// - **Both paths**: where the account has a direct path and nothing compared
///   the two on this network lately, the test is due even with a current
///   reading, and measures the regular path and then the direct one with no
///   target, so neither stops early. The server's `retest_after` holds it
///   too. One that ran to its end is not repeated within
///   ``comparisonRetryInterval``; one that playback held off or cut short
///   is run once the media stops.
/// - **Current**: a reading younger than the server's
///   `bandwidth_probe_max_age_seconds`; none is current until that is known.
///   A settled rate proves the link; a lower bound proves it only while it
///   reaches the current target.
/// - **Not**: while media plays or starts (a video player loading or
///   playing, ``isMediaActive``, then ``playbackQuietPeriod`` for automatic
///   tests), on a metered or cellular network, or with Silo in the
///   background, hidden or minimized. A test running when one of these begins
///   is cancelled and measured nothing.
/// - **Failures** wait for the next check. A 429 holds automatic tests
///   against the server that sent it until its `Retry-After`, on any network
///   and across sign-ins, while the app runs.
/// - **Test speed** (``runNow()``) runs the accurate test whenever no media
///   plays, even with automatic tests off or a current reading. Its result
///   replaces the playback sample; an automatic test's does not.
/// - **Reporting**: every measurement is POSTed with the transport it was
///   taken on. A result the server refuses is not kept.
@MainActor
@Observable
final class BandwidthProbeScheduler {
    static let shared = BandwidthProbeScheduler(server: LiveBandwidthProbeServer())

    /// Lets the first screen settle before a look that may test.
    nonisolated static let startDelay: TimeInterval = 5
    /// How long after a playback start automatic tests hold off: media is
    /// still loading for a while after the start itself.
    nonisolated static let playbackQuietPeriod: TimeInterval = 60

    /// How soon a test of both paths that measured no direct speed may run
    /// again on the same connection. It spends up to 200 MB.
    nonisolated static let comparisonRetryInterval: TimeInterval = 60 * 60

    /// What a test came to.
    enum Outcome: Equatable {
        case measured(BandwidthMeasurement)
        /// Measured, but the server did not store it: it refused it (the
        /// result is not kept) or the report failed in transport (it is).
        case notSaved(BandwidthMeasurement)
        /// HTTP 429: try again after `retryAfterSeconds`.
        case rateLimited(retryAfterSeconds: Int)
        /// The server refused the download: no media path serves probes.
        case unavailable
        /// The test measured nothing.
        case tooLittleData
        /// The request or the capability read failed, or the first byte never
        /// came.
        case networkError
        /// A metered or cellular network: speed tests are skipped.
        case metered
        case offline
        /// Media is playing or starting; a test would slow it and
        /// under-measure.
        case playbackActive
        /// Signed out, or the server does not advertise `connection_speed_v1`
        /// with a probe URL.
        case notSupported
        /// The network or server changed, or Silo left the foreground, before
        /// the test finished.
        case interrupted
    }

    /// The latest speed test on the active server and connection: this
    /// device's own, or the server's when that is newer. Kept past its
    /// lifetime so Settings can show it; nil once the connection or session
    /// changes.
    private(set) var probeReading: BandwidthReading?
    /// The server's playback sample for this connection.
    private(set) var playbackSample: BandwidthReading?
    /// The network in use.
    private(set) var network: BandwidthProbeNetwork = .offline
    /// Moves on with every change of connection: another network, metering,
    /// or the local route to the server coming or going. Settings reads the
    /// connection again on each.
    private(set) var connectionRevision: UInt64 = 0
    private(set) var isProbing = false
    /// The direct path's speed from the latest test on this connection that
    /// measured it. The server keeps its copy under the
    /// direct connection, which the connection read does not return, so this
    /// lasts only as long as the app runs on this connection.
    private(set) var directReading: BandwidthReading?
    /// The last test on this connection found no direct path to measure.
    /// Settings says so in place of a direct speed.
    private(set) var directSpeedUnavailable = false
    /// The connection read after the probe can use up some or all of the
    /// wait. Settings needs only what remains when the test returns.
    @ObservationIgnored private var directRetryDeadline: Date?
    var directRetryAfterSeconds: TimeInterval? {
        guard let directRetryDeadline else { return nil }
        let remaining = directRetryDeadline.timeIntervalSince(clock.now)
        return remaining > 0 ? remaining : nil
    }

    /// Whether other media plays, such as audio. The app sets it; video
    /// players report themselves (``playbackStarting(by:)``,
    /// ``videoPlayer(_:isActive:)``).
    @ObservationIgnored var isMediaActive: @MainActor () -> Bool = { false }
    /// The server whose local route requests take now, if any.
    @ObservationIgnored var localRouteServerId: @MainActor () -> String? = { LocalRoute.active?.serverID }
    /// Waits for the plan summaries on their way before each connection read:
    /// one that carries playback headroom changes what the server answers.
    @ObservationIgnored var planSummariesSent: @MainActor () async -> Void = {
        await PlanSummaryJournal.shared.waitForSends()
    }

    /// One test, and the outcome it ends with when something cancels it.
    private final class Run {
        /// **Test speed**'s accurate test, rather than an automatic one.
        let isTestSpeed: Bool
        /// An automatic test that measures both paths.
        let comparesRoutes: Bool
        var task: Task<Outcome, Never>?
        var cancelledFor: Outcome?

        init(isTestSpeed: Bool, comparesRoutes: Bool) {
            self.isTestSpeed = isTestSpeed
            self.comparesRoutes = comparesRoutes
        }
    }

    /// Whose readings these are: a server, over a network and route.
    private struct ReadingsKey: Equatable {
        let serverId: String
        let connection: String
    }

    @ObservationIgnored private let server: BandwidthProbeServer
    @ObservationIgnored private let clock: PlayerPromptClock
    /// Follows the scene: false until it first becomes active, so a launch
    /// into the background reads and tests nothing.
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private var isHidden = false
    @ObservationIgnored private var session: BandwidthProbeSession?
    /// The connection the scheduler last checked: network and route.
    @ObservationIgnored private var checkedConnection: String?
    @ObservationIgnored private var readingsKey: ReadingsKey?
    /// The speed test settings the server sent for this session.
    @ObservationIgnored private var lastTarget: BandwidthProbeTarget?
    @ObservationIgnored private var lastPlaybackStart: Date?
    /// A 429's `Retry-After` per server: no automatic test against it before
    /// then, on any network.
    @ObservationIgnored private var rateLimits: [String: Date] = [:]
    @ObservationIgnored private var timer: PlayerPromptTimer?
    @ObservationIgnored private var retestTimer: PlayerPromptTimer?
    @ObservationIgnored private var retestAfter: Date?
    @ObservationIgnored private var constrained = false
    /// When the last automatic test of both paths ran to its end on this
    /// connection, whatever it measured. One cut short leaves it.
    @ObservationIgnored private var lastComparison: Date?
    @ObservationIgnored private var inFlight: Run?
    @ObservationIgnored private var isLooking = false
    /// A look came while an earlier look or test was finishing.
    @ObservationIgnored private var looksAgain = false
    /// Every event that stops a test, counted with the latest reason, even
    /// with no test running: a Test speed waiting for the test it replaced
    /// has no run of its own to cancel yet.
    @ObservationIgnored private var interruption = (count: 0, reason: Outcome.interrupted)
    /// The check's read; the look that follows waits for it.
    @ObservationIgnored private var checkRead: Task<Bool, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    /// Video players loading or playing. Weak, so a player that goes away
    /// without saying so cannot hold tests off.
    @ObservationIgnored private let videoPlayers = NSHashTable<AnyObject>.weakObjects()

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "BandwidthProbe")

    init(server: BandwidthProbeServer, clock: PlayerPromptClock? = nil) {
        self.server = server
        self.clock = clock ?? LivePlayerPromptClock()
    }

    // MARK: - Playback

    /// A start needs a current probe for its server, network and media route.
    /// Playback can raise that estimate, but by itself may only show how
    /// fast the previous title needed to load.
    func freshEstimateKbps(forServer serverId: String?, overLocalRoute: Bool) -> Int? {
        guard readingsApply(toServer: serverId, overLocalRoute: overLocalRoute) else { return nil }
        let now = clock.now
        guard let probe = current(probeReading, at: now) else { return nil }
        guard let sample = current(playbackSample, at: now) else { return probe.kbps }
        return max(probe.kbps, sample.kbps)
    }

    /// ``freshEstimateKbps(forServer:overLocalRoute:)`` for the active
    /// session over the route requests take now.
    func freshEstimateKbps() -> Int? {
        freshEstimateKbps(forServer: session?.serverId, overLocalRoute: routeIsLocal)
    }

    /// The highest current reading over the route requests take now, a
    /// playback sample alone included. It times how long a film's first
    /// seconds take to load, and never goes out as a start's estimate.
    func currentSpeedKbps() -> Int? {
        guard readingsApply(toServer: session?.serverId, overLocalRoute: routeIsLocal) else { return nil }
        return currentReadings.map(\.kbps).max()
    }

    private func readingsApply(toServer serverId: String?, overLocalRoute: Bool) -> Bool {
        guard network.isConnected, !network.isMetered, let serverId, serverId == session?.serverId else { return false }
        return readingsKey == ReadingsKey(serverId: serverId, connection: connection(local: overLocalRoute))
    }

    /// Playback is starting: stops a running test and holds off new ones
    /// while the media loads. The readings stay. A video `player` keeps tests
    /// off while it loads or plays (``videoPlayer(_:isActive:)``) and until
    /// ``playbackEnded(by:)``, whichever way it is presented, including
    /// picture in picture.
    func playbackStarting(by player: AnyObject? = nil) {
        if let player { videoPlayers.add(player) }
        lastPlaybackStart = clock.now
        cancelInFlight(.playbackActive)
    }

    /// A video `player` began or stopped loading or playing. A paused player
    /// does not hold tests off; resuming stops a running test.
    func videoPlayer(_ player: AnyObject, isActive: Bool) {
        if isActive {
            videoPlayers.add(player)
            cancelInFlight(.playbackActive)
        } else {
            videoPlayers.remove(player)
        }
    }

    /// The video `player` stopped for good.
    func playbackEnded(by player: AnyObject) {
        videoPlayers.remove(player)
        guard videoPlayers.allObjects.isEmpty, !isMediaActive() else { return }
        if constrained {
            check()
        } else {
            Task { await scheduleComparisonIfDue(checksNow: true) }
        }
    }

    /// Media held a test of both paths off, or cut it short, and has
    /// stopped: a check runs once the quiet period ends, which a look would
    /// otherwise wait for only where the ordinary test is due. With
    /// `checksNow` it runs at once where that period is over.
    private func scheduleComparisonIfDue(checksNow: Bool) async {
        guard let session, let target = lastTarget, comparisonIsAllowed, !routeIsLocal, isActive, target.automatic,
              await server.needsRouteComparison(target, network: network.key, waitsForPath: false),
              self.session == session, videoPlayers.allObjects.isEmpty, !isMediaActive() else { return }
        let quietEnds = lastPlaybackStart.map { $0.addingTimeInterval(Self.playbackQuietPeriod) } ?? clock.now
        let remaining = quietEnds.timeIntervalSince(clock.now)
        if remaining > 0 {
            armRetestTimer(after: remaining)
        } else if checksNow {
            check()
        }
    }

    /// Snapshot of the active session and connection when a plan was adopted, so
    /// outgoing playback headroom only replaces a reading of that same session,
    /// network, and route.
    struct RecoveryScope: Equatable, Sendable {
        fileprivate let session: BandwidthProbeSession
        fileprivate let connection: String
        fileprivate let connectionRevision: UInt64
    }

    /// Captures the active session and connection (pass `overLocalRoute: false`
    /// when a plan plays over the saved remote address, such as an Automatic
    /// device's Watch Party).
    func recoveryScope(overLocalRoute: Bool? = nil) -> RecoveryScope? {
        guard let session else { return nil }
        return RecoveryScope(
            session: session,
            connection: connection(local: overLocalRoute ?? routeIsLocal),
            connectionRevision: connectionRevision
        )
    }

    /// Marks the active connection constrained (e.g. a plan carrying `bandwidth_limit`).
    func noteConstrainedPlayback() {
        constrained = true
    }

    /// A plan's summary reported `headroomKbps` after `cleanPlayedMs` of
    /// clean playback. A current settled probe it outgrew is replaced with the
    /// headroom as a lower bound measured now, as the server replaces its
    /// copy when the summary reaches it, so the next start sends no stale
    /// slow estimate. Outgrown means measured before the clean window began,
    /// below the speed test's target where one is known, and with the
    /// headroom at least 1.25 times it, rounded up.
    func notePlaybackRecovery(
        headroomKbps: Int,
        cleanPlayedMs: Int,
        scope: RecoveryScope? = nil
    ) {
        if let scope {
            guard scope.session == session,
                  scope.connectionRevision == connectionRevision,
                  scope.connection == currentConnection else { return }
        }
        let now = clock.now
        guard cleanPlayedMs >= UpstreamReadMeter.minHeadroomCleanPlayedMs,
              (BufferingQualityController.minEstimateKbps...1_000_000).contains(headroomKbps),
              let probe = current(probeReading, at: now),
              !probe.lowerBound else { return }
        guard probe.measuredAt <= now.addingTimeInterval(-TimeInterval(cleanPlayedMs) / 1000) else { return }
        if let target = lastTarget?.targetKbps, probe.kbps >= target { return }
        guard headroomKbps >= (probe.kbps * 5 + 3) / 4 else { return }
        probeReading = BandwidthReading(kbps: headroomKbps, lowerBound: true, measuredAt: now, source: probe.source)
    }

    // MARK: - Settings

    /// **Test speed**: runs the accurate test and reports it. Refuses while
    /// media plays or on a metered network; replaces a running automatic test
    /// and joins a running **Test speed**. A result the server stores replaces
    /// its playback sample, so the connection is read again afterwards.
    func runNow() async -> Outcome {
        if let refused = gate(automatic: false) { return refused }
        let outcome = await probeOnce(testSpeed: true)
        if case .measured = outcome, let session { await read(for: session) }
        return outcome
    }

    // MARK: - App inputs

    /// Begins following the network, on every platform
    /// (``PlaybackNetworkMonitor`` runs only where a cellular quality
    /// applies). Safe to call more than once.
    func followNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let network = BandwidthProbeNetwork(path)
            Task { @MainActor in self?.networkChanged(network) }
        }
        monitor.start(queue: DispatchQueue(label: "org.siloserver.silo.bandwidth-probe-path")) // i18n-ignore: queue label
        pathMonitor = monitor
    }

    /// The scene became active, or left for the background.
    func setForeground(_ foreground: Bool) {
        guard foreground != isForeground else { return }
        isForeground = foreground
        activityChanged()
    }

    /// On a Mac: the app is hidden, or every window it could play in is
    /// minimized.
    func setHidden(_ hidden: Bool) {
        guard hidden != isHidden else { return }
        isHidden = hidden
        Self.logger.notice("app \(hidden ? "hidden" : "visible", privacy: .public)")
        activityChanged()
    }

    /// A profile signed in, or nil once none is. Every sign-in is a check,
    /// and what the last session held is discarded.
    func setActiveSession(_ next: BandwidthProbeSession?) {
        guard next != session else {
            if next != nil { Self.logger.notice("sign-in for the current session ignored") }
            return
        }
        Self.logger.notice("server \(next == nil ? "signed out" : "signed in", privacy: .public)")
        session = next
        forget()
        cancelInFlight(.interrupted)
        if next != nil {
            check()
        } else {
            timer?.cancel()
            timer = nil
            retestTimer?.cancel()
            retestTimer = nil
        }
    }

    /// ``setActiveSession(_:)`` for a server alone.
    func setActiveServer(_ serverId: String?) {
        setActiveSession(serverId.map { BandwidthProbeSession(serverId: $0) })
    }

    /// Another network has its own readings on the server: a check reads them
    /// before anything is tested.
    func networkChanged(_ next: BandwidthProbeNetwork) {
        let changed = next.key != network.key
        network = next
        guard changed else { return }
        Self.logger.notice("network changed: \(next.isConnected ? next.transport : "offline", privacy: .public)")
        connectionChanged()
    }

    /// The local route to a server came or went: requests, and the readings
    /// they return, now take another path.
    func localRouteChanged() {
        guard let checkedConnection, checkedConnection != currentConnection else { return }
        Self.logger.notice("local route \(self.routeIsLocal ? "up" : "down", privacy: .public)")
        connectionChanged()
    }

    // MARK: - Check

    private var isActive: Bool { isForeground && !isHidden }

    private var routeIsLocal: Bool {
        guard let serverId = session?.serverId else { return false }
        return localRouteServerId() == serverId
    }

    private func connection(local: Bool) -> String {
        "\(network.key)|\(local ? "local" : "remote")"
    }

    /// The network in use and the route requests take now.
    private var currentConnection: String { connection(local: routeIsLocal) }

    private func connectionChanged() {
        connectionRevision &+= 1
        forget()
        cancelInFlight(.interrupted)
        check()
    }

    private func activityChanged() {
        if isActive {
            check()
        } else {
            timer?.cancel()
            timer = nil
            retestTimer?.cancel()
            retestTimer = nil
            cancelInFlight(.interrupted)
        }
    }

    private func forget() {
        readingsKey = nil
        directReading = nil
        directSpeedUnavailable = false
        directRetryDeadline = nil
        probeReading = nil
        playbackSample = nil
        lastTarget = nil
        retestAfter = nil
        constrained = false
        lastComparison = nil
        retestTimer?.cancel()
        retestTimer = nil
        checkRead?.cancel()
        checkRead = nil
    }

    /// A reading dated ahead of the device by the server's clock is as
    /// fresh as one taken now.
    private func current(_ reading: BandwidthReading?, at now: Date) -> BandwidthReading? {
        guard let reading, let maxAge = lastTarget?.maxAge else { return nil }
        return max(0, now.timeIntervalSince(reading.measuredAt)) < maxAge ? reading : nil
    }

    private var currentReadings: [BandwidthReading] {
        let now = clock.now
        return [probeReading, playbackSample].compactMap { current($0, at: now) }
    }

    /// A current settled reading proves the link; a current lower bound only
    /// while it reaches the target. With no target there is nothing to prove.
    /// When the server supplies `retest_after`, it governs both ways: do not
    /// probe early before the deadline, and treat the link as due once reached.
    private var linkIsProven: Bool {
        if let retestAfter {
            return clock.now < retestAfter
        }
        return currentReadings.contains { reading in
            guard reading.lowerBound, let target = lastTarget?.targetKbps else { return true }
            return reading.kbps >= target
        }
    }

    private func armRetestTimer(after delay: TimeInterval) {
        retestTimer?.cancel()
        retestTimer = nil
        guard delay > 0 else { return }
        retestTimer = clock.schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.retestTimer = nil
            if self.videoPlayers.allObjects.isEmpty && !self.isMediaActive() {
                self.check()
            }
        }
    }

    private func scheduleRetestWakeup() {
        retestTimer?.cancel()
        retestTimer = nil
        guard isActive, lastTarget?.automatic == true, let deadline = retestAfter else { return }
        let now = clock.now
        guard deadline > now else { return }
        var wakeAt = deadline
        if videoPlayers.allObjects.isEmpty, !isMediaActive(), let lastPlaybackStart {
            let quietEnds = lastPlaybackStart.addingTimeInterval(Self.playbackQuietPeriod)
            if quietEnds > wakeAt {
                wakeAt = quietEnds
            }
        }
        armRetestTimer(after: wakeAt.timeIntervalSince(now))
    }

    /// When a recovery probe is otherwise due and blocked solely by
    /// `playbackQuietPeriod` while no media is active, schedules `retestTimer`
    /// for the remaining quiet period so recovery runs once the quiet window ends.
    private func scheduleQuietPeriodWakeupIfDue(for session: BandwidthProbeSession) {
        guard isActive,
              let target = lastTarget, target.automatic,
              !linkIsProven,
              network.isConnected, !network.isMetered,
              videoPlayers.allObjects.isEmpty, !isMediaActive() else { return }
        if let until = rateLimits[session.serverId], clock.now < until { return }
        guard let lastPlaybackStart else { return }
        let remaining = lastPlaybackStart.addingTimeInterval(Self.playbackQuietPeriod).timeIntervalSince(clock.now)
        guard remaining > 0 else { return }
        armRetestTimer(after: max(remaining, 0.001))
    }

    /// Keeps the newer probe, the server's or this device's own, and the
    /// server's playback sample.
    private func adopt(_ stored: BandwidthStoredReadings, key: ReadingsKey) {
        if readingsKey != key { probeReading = nil }
        readingsKey = key
        if let probe = stored.probe, probe.measuredAt >= (probeReading?.measuredAt ?? .distantPast) {
            probeReading = probe
        }
        playbackSample = stored.playbackSample
        retestAfter = stored.retestAfter
        constrained = stored.learnedLimitPresent || stored.retestAfter != nil
        scheduleRetestWakeup()
    }

    private func cancelInFlight(_ reason: Outcome) {
        interruption = (interruption.count + 1, reason)
        guard let run = inFlight, run.cancelledFor == nil else { return }
        run.cancelledFor = reason
        run.task?.cancel()
    }

    /// Reads the server's settings and readings now for early starts, then
    /// looks once the first screen has settled.
    private func check() {
        guard let session, isActive else {
            Self.logger.notice("check skipped: \(self.session == nil ? "no server" : "not visible", privacy: .public)")
            return
        }
        checkedConnection = currentConnection
        checkRead?.cancel()
        checkRead = Task { await read(for: session) }
        timer?.cancel()
        timer = clock.schedule(after: Self.startDelay) { [weak self] in
            guard let self else { return }
            self.timer = nil
            Task { await self.look() }
        }
    }

    /// Reads the speed-test settings and, if the server has a speed test,
    /// the stored readings, and adopts them. False when either read failed:
    /// nothing held changes then.
    @discardableResult
    private func read(for session: BandwidthProbeSession) async -> Bool {
        guard self.session == session, isActive, network.isConnected else {
            Self.logger.notice("connection read skipped: \(self.network.isConnected ? "session or visibility changed" : "offline", privacy: .public)")
            return false
        }
        let connection = currentConnection
        let target: BandwidthProbeTarget
        let stored: BandwidthStoredReadings
        do {
            guard let advertised = try await server.target() else {
                if self.session == session {
                    Self.logger.notice("connection read skipped: no speed test on this server")
                }
                return false
            }
            target = advertised
            await planSummariesSent()
            stored = try await server.storedReadings()
        } catch {
            Self.logger.notice("connection read failed: \(String(describing: type(of: error)), privacy: .public)")
            return false
        }
        guard self.session == session, target.serverId == session.serverId,
              connection == currentConnection, !Task.isCancelled else { return false }
        lastTarget = target
        adopt(stored, key: ReadingsKey(serverId: session.serverId, connection: connection))
        Self.logger.notice("connection read: \(self.currentReadings.count, privacy: .public) current reading(s)")
        return true
    }

    /// After a check's read: tests if automatic tests are on and nothing
    /// current proves the link, reading once more just before.
    private func look() async {
        guard let session, isActive else { return }
        guard !isLooking, inFlight == nil else {
            // One from before a session or connection change; this change's
            // look runs once it finishes rather than being lost.
            looksAgain = true
            return
        }
        isLooking = true
        defer {
            isLooking = false
            lookAgainIfAsked()
        }
        guard await checkRead?.value == true, self.session == session else { return }
        let comparesNow = await comparisonIsDue(for: session, waitsForPath: false)
        await runTestIfDue(for: session, comparesRoutes: comparesNow)
        // Only once the ordinary test had its turn is a direct path that is
        // still coming up waited for.
        guard !comparesNow else { return }
        if await comparisonIsDue(for: session, waitsForPath: true) {
            await runTestIfDue(for: session, comparesRoutes: true)
        } else {
            await scheduleComparisonIfDue(checksNow: false)
        }
    }

    private func runTestIfDue(for session: BandwidthProbeSession, comparesRoutes: Bool) async {
        guard self.session == session else { return }
        guard testIsDue(for: session, comparesRoutes: comparesRoutes) else {
            scheduleQuietPeriodWakeupIfDue(for: session)
            return
        }
        // The stored readings may have changed since the check.
        guard await read(for: session), self.session == session else { return }
        guard testIsDue(for: session, comparesRoutes: comparesRoutes) else {
            scheduleQuietPeriodWakeupIfDue(for: session)
            return
        }
        let probedRevision = connectionRevision
        let outcome = await probeOnce(testSpeed: false, comparesRoutes: comparesRoutes)
        if case .measured(let measurement) = outcome,
           self.session == session,
           connectionRevision == probedRevision {
            let subTarget = lastTarget?.targetKbps.map { measurement.kbps < $0 } ?? false
            // The server dates its next retest from this probe. A read that
            // fails leaves the next check to fetch it; the limit expires anyway.
            if constrained || retestAfter != nil || subTarget {
                await read(for: session)
            }
        }
    }

    /// Whether a test should measure both paths. With `waitsForPath` it can
    /// take some seconds, so whatever else holds a test off is asked first.
    private func comparisonIsDue(for session: BandwidthProbeSession, waitsForPath: Bool) async -> Bool {
        guard self.session == session, !routeIsLocal, testIsDue(for: session, comparesRoutes: true),
              let target = lastTarget else { return false }
        let connection = currentConnection
        let isNeeded = await server.needsRouteComparison(target, network: network.key, waitsForPath: waitsForPath)
        return isNeeded && connection == currentConnection
    }

    /// The server's hold on tests applies to one of both paths too: its
    /// result could lift a limit the server has just learned.
    private var comparisonIsAllowed: Bool {
        if let retestAfter, clock.now < retestAfter { return false }
        guard let lastComparison else { return true }
        return clock.now.timeIntervalSince(lastComparison) >= Self.comparisonRetryInterval
    }

    private func testIsDue(for session: BandwidthProbeSession, comparesRoutes: Bool) -> Bool {
        // Checked after every read too: the app can hide while one waits.
        guard isActive, let target = lastTarget, target.automatic,
              comparesRoutes ? comparisonIsAllowed : !linkIsProven else { return false }
        if let until = rateLimits[session.serverId], clock.now < until { return false }
        return gate(automatic: true) == nil
    }

    /// Why a test may not run now, or nil when it may. The quiet period after
    /// a playback start holds only automatic tests.
    private func gate(automatic: Bool) -> Outcome? {
        if session == nil { return .notSupported }
        if !network.isConnected { return .offline }
        if network.isMetered { return .metered }
        if !videoPlayers.allObjects.isEmpty || isMediaActive() { return .playbackActive }
        if automatic, let lastPlaybackStart,
           clock.now.timeIntervalSince(lastPlaybackStart) < Self.playbackQuietPeriod {
            return .playbackActive
        }
        return nil
    }

    // MARK: - Test

    private func lookAgainIfAsked() {
        guard looksAgain, !isLooking, inFlight == nil else { return }
        looksAgain = false
        Task { await look() }
    }

    /// Runs **Test speed**'s accurate test (`testSpeed`) or an automatic quick
    /// one, or joins the test already running. **Test speed** replaces a
    /// running automatic test, so it always measures accurately.
    private func probeOnce(testSpeed: Bool, comparesRoutes: Bool = false) async -> Outcome {
        while let running = inFlight, let task = running.task {
            guard testSpeed, !running.isTestSpeed else { return await task.value }
            cancelInFlight(.interrupted)
            // The app hiding, the network changing or playback starting while
            // this waits stops it too.
            let waitedFrom = interruption.count
            _ = await task.value
            if interruption.count != waitedFrom { return interruption.reason }
        }
        let run = Run(isTestSpeed: testSpeed, comparesRoutes: comparesRoutes)
        if testSpeed { directRetryDeadline = nil }
        inFlight = run
        isProbing = true
        let task = Task { [weak self] () -> Outcome in
            guard let self else { return .interrupted }
            let outcome = await self.measureAndReport(run)
            if self.inFlight === run {
                self.inFlight = nil
                self.isProbing = false
            }
            self.lookAgainIfAsked()
            return outcome
        }
        run.task = task
        return await task.value
    }

    private func measureAndReport(_ run: Run) async -> Outcome {
        let target: BandwidthProbeTarget
        do {
            guard let found = try await server.target() else { return run.cancelledFor ?? .notSupported }
            target = found
        } catch {
            return run.cancelledFor ?? .networkError
        }
        if let reason = run.cancelledFor { return reason }
        if let refused = gate(automatic: !run.isTestSpeed) { return refused }
        guard target.serverId == session?.serverId else { return .interrupted }
        lastTarget = target
        // The admin can have turned automatic tests off since the look.
        guard run.isTestSpeed || target.automatic else { return .interrupted }
        // **Test speed** measures the direct path too where the account has
        // one, each path on half the bytes; an automatic test does when it
        // was started to compare them. Not over the Local route: the direct
        // path carries nothing there, and its probe is refused.
        let comparesDirect = if routeIsLocal {
            false
        } else if run.isTestSpeed {
            await server.measuresDirect(target)
        } else {
            run.comparesRoutes
        }
        if let reason = run.cancelledFor { return reason }
        let mode: BandwidthProbeMeter.Mode = if run.isTestSpeed {
            comparesDirect ? .compare : .accurate
        } else {
            // A quick test proves the target the server sends now.
            comparesDirect ? .quickCompare : .quick(targetKbps: target.targetKbps)
        }
        let measuredOn = network
        let measuredOver = currentConnection
        let measuredFor = session
        let startedAt = clock.now
        let result: BandwidthProbeResult
        do {
            result = try await server.measure(target, mode: mode)
        } catch {
            return run.cancelledFor ?? (error is CancellationError ? .interrupted : .networkError)
        }
        if let reason = run.cancelledFor { return reason }
        let rate: BandwidthProbeMeter.Measurement
        // Travels beside the measurement, never in it: a receipt is the
        // server's token and has no place in a reading or a log.
        let receipt: String?
        let networkProtocol: String?
        switch result {
        case .measured(let measured, let received, let negotiated):
            rate = measured
            receipt = received
            networkProtocol = negotiated
        case .rateLimited(let seconds):
            Self.logger.notice("speed test rate limited: retry after \(seconds, privacy: .public) s")
            // Any test's 429 holds automatic tests against that server.
            rateLimits[target.serverId] = clock.now.addingTimeInterval(TimeInterval(seconds))
            return .rateLimited(retryAfterSeconds: seconds)
        case .unavailable(let status):
            Self.logger.notice("speed test refused: HTTP \(status, privacy: .public)")
            return .unavailable
        case .tooLittleData:
            Self.logger.notice("speed test measured nothing")
            return .tooLittleData
        case .networkError(let reason):
            Self.logger.notice("speed test failed: \(reason, privacy: .public)")
            return .networkError
        }
        // A result outside the contract's range is never kept or sent.
        guard (BandwidthProbe.minKbps...BandwidthProbe.maxKbps).contains(rate.kbps) else {
            Self.logger.notice("speed test out of range: \(rate.kbps, privacy: .public) kbps")
            return .tooLittleData
        }
        // A change mid-test cancels it; this catches one that raced its end.
        guard network.key == measuredOn.key, session == measuredFor,
              currentConnection == measuredOver else { return .interrupted }
        let measurement = BandwidthMeasurement(
            kbps: rate.kbps,
            lowerBound: rate.lowerBound,
            bytes: rate.bytes,
            durationMs: rate.durationMs,
            transport: measuredOn.transport,
            measuredAt: clock.now,
            manual: run.isTestSpeed
        )
        // A playback start must not cut the report short: the result is
        // already measured.
        let server = server
        let report = await Task { await server.report(measurement, receipt: receipt, to: target) }.value
        Self.logger.notice(
            "speed test: \(measurement.kbps, privacy: .public) kbps\(measurement.lowerBound ? " or faster" : "", privacy: .public) over \(measurement.durationMs, privacy: .public) ms on \(measurement.transport, privacy: .public), \(String(describing: report), privacy: .public)"
        )
        // A result the server refused is not kept; one it never heard about
        // still describes this connection, while it and the session it was
        // measured for are still the ones in use.
        if report != .refused, session == measuredFor, currentConnection == measuredOver {
            let key = ReadingsKey(serverId: target.serverId, connection: measuredOver)
            // The server clears its playback sample when it stores a Test
            // speed result, so an older, higher sample cannot outvote it.
            if readingsKey != key || (run.isTestSpeed && report == .stored) { playbackSample = nil }
            readingsKey = key
            probeReading = measurement.reading
        }
        await server.record(
            DirectSpeedTestReading(
                path: .regular, rate: rate, startedAt: startedAt, manual: run.isTestSpeed,
                networkProtocol: networkProtocol),
            for: target)
        if comparesDirect, run.cancelledFor == nil, network.key == measuredOn.key, session == measuredFor,
           currentConnection == measuredOver {
            await measureDirect(
                run, target: target, mode: mode, transport: measuredOn.transport,
                regularKbps: report == .refused ? nil : rate.kbps)
            if run.comparesRoutes, run.cancelledFor == nil { lastComparison = clock.now }
        }
        return report == .stored ? .measured(measurement) : .notSaved(measurement)
    }

    /// The second leg of a test of both paths: the same download over the
    /// direct path (silo-direct contract v1, step 10). Its result goes to the
    /// server with its receipt, which files it under the direct connection,
    /// and to the Direct connections client. With the first leg's
    /// `regularKbps` it makes the comparison that later starts go by, unless
    /// the server refused either result (nil for the first). It never
    /// changes the test's outcome, which is the regular path's.
    ///
    /// Settings shows what the last leg that ran found. A leg the server's
    /// rate limit refused did not run, and neither did one that was
    /// cancelled or could not be asked for: they leave ``directReading``
    /// and ``directSpeedUnavailable`` as they were.
    private func measureDirect(_ run: Run, target: BandwidthProbeTarget, mode: BandwidthProbeMeter.Mode,
                               transport: String, regularKbps: Int?) async {
        let measuredOn = network
        let measuredOver = currentConnection
        let measuredFor = session
        let startedAt = clock.now
        let result: BandwidthProbeResult
        do {
            result = try await server.measureDirect(target, mode: mode)
        } catch is DirectSpeedTestNotStarted {
            Self.logger.notice("direct speed test not started")
            return
        } catch {
            if !(error is CancellationError) {
                Self.logger.notice("direct speed test failed: \(BandwidthProbeDownload.describe(error), privacy: .public)")
                // The leg ran and failed, which is no missing path.
                if run.cancelledFor == nil { directSpeedUnavailable = false }
            }
            return
        }
        guard run.cancelledFor == nil else { return }
        // Whatever a leg that ran found, it replaces an earlier "Direct
        // unavailable"; only one that found no path sets it again below.
        let ran = if case .rateLimited = result { false } else { true }
        if ran { directSpeedUnavailable = false }
        switch result {
        case .measured(let rate, let receipt, let networkProtocol):
            guard (BandwidthProbe.minKbps...BandwidthProbe.maxKbps).contains(rate.kbps),
                  network.key == measuredOn.key, session == measuredFor, currentConnection == measuredOver else { return }
            let measurement = BandwidthMeasurement(
                kbps: rate.kbps, lowerBound: rate.lowerBound, bytes: rate.bytes, durationMs: rate.durationMs,
                transport: transport, measuredAt: clock.now, manual: run.isTestSpeed)
            // The receipt is what names the direct connection. Without one
            // the server would file the result under the regular path.
            var report: BandwidthReportResult?
            if let receipt {
                let server = server
                report = await Task { await server.report(measurement, receipt: receipt, to: target) }.value
            }
            Self.logger.notice(
                "direct speed test: \(measurement.kbps, privacy: .public) kbps\(measurement.lowerBound ? " or faster" : "", privacy: .public) over \(measurement.durationMs, privacy: .public) ms, \(report.map { String(describing: $0) } ?? "not reported: no receipt", privacy: .public)"
            )
            await server.record(
                DirectSpeedTestReading(
                    path: .direct, rate: rate, startedAt: startedAt, manual: run.isTestSpeed,
                    networkProtocol: networkProtocol),
                for: target)
            if let regularKbps, report != .refused {
                await server.record(
                    DirectRouteComparison(
                        regularKbps: regularKbps, directKbps: rate.kbps, directIsLowerBound: rate.lowerBound,
                        measuredAt: measurement.measuredAt),
                    network: measuredOn.key, for: target)
            }
            // A result the server refused is not kept, as for the regular path.
            if report != .refused, session == measuredFor, currentConnection == measuredOver {
                directReading = measurement.reading
            }
        case .unavailable(status: 0):
            Self.logger.notice("direct speed test: no direct path")
            directSpeedUnavailable = true
            // What an earlier test measured was a path that is gone. A later
            // test that fails some other way must not bring it back.
            directReading = nil
        case .unavailable(let status):
            // The download was refused over a path that is there.
            Self.logger.notice("direct speed test refused: HTTP \(status, privacy: .public)")
        case .rateLimited(let seconds):
            Self.logger.notice("direct speed test rate limited: retry after \(seconds, privacy: .public) s")
            let deadline = clock.now.addingTimeInterval(TimeInterval(seconds))
            rateLimits[target.serverId] = deadline
            directRetryDeadline = deadline
        case .tooLittleData:
            Self.logger.notice("direct speed test measured nothing")
        case .networkError(let reason):
            Self.logger.notice("direct speed test failed: \(reason, privacy: .public)")
        }
    }
}
