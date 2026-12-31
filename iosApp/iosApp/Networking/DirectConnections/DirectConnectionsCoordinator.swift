import Foundation
import Observation
import OSLog
import SiloDirect
import Synchronization

/// One server and one account's Direct connections. It owns the Silo Direct
/// bundle's client for that pair and is the only code that talks to it: it
/// hands over the capability document and the device's inputs, reads the
/// status on every change, and does each action the status lists (contract
/// v1 in the silo-direct repository, steps 2 to 4, 8 and 12).
///
/// ``DirectConnections`` makes one for the account in use and closes it when
/// that account signs out or another takes its place.
@MainActor
@Observable
final class DirectConnectionsCoordinator {
    /// The server and account a client is made for.
    struct Pair: Equatable, Sendable {
        /// The deployment's `server_id`, from `GET /api/v2/system/identity`.
        let serverID: String
        /// The server's ID of the account (`Account.serverUserId`).
        let accountID: String
        /// The saved address the client is created for. Another address of
        /// the same server is another client with the same storage key.
        let baseURL: URL
        /// How the rest of the app names the same pair: `ServerEntry.id` and
        /// `Account.localAccountId`.
        let registryServerID: String
        let localAccountID: String

        /// The saved account, as this device's stores name it.
        var account: AccountSelection {
            AccountSelection(serverId: registryServerID, localAccountId: localAccountID)
        }

        /// Names the pair to the bundle, which stores the device's node key
        /// under it. Each value is written after its length, so no two pairs
        /// spell the same key, and every verified address of one server
        /// shares it. It holds no credential.
        var storageKey: String {
            "silo-direct-v1:\(serverID.utf8.count):\(serverID)\(accountID.utf8.count):\(accountID)"
        }
    }

    /// How long sign-out waits for the withdrawal before it goes on without
    /// an answer. The server also withdraws the enrollment when the session
    /// ends, so a withdrawal that never arrives leaves nothing behind.
    static let withdrawalTimeout: Duration = .seconds(5)
    /// When a capability refetch the bundle asked for is tried again after a
    /// failure. After the last, the next refetch the app makes satisfies the
    /// action.
    static let capabilityRetryDelays: [Duration] = [.seconds(5), .seconds(30)]
    /// How long the engine gets to find a direct path before a start on an
    /// Automatic device goes out on the regular path. It counts from when the
    /// engine began to look (it started, or the path it had dropped), so a
    /// start waits out only what is left of it, and one that comes later
    /// waits for nothing.
    ///
    /// On simulators against a remote server the path came up 3.0 to 4.8 s
    /// after the engine started, and on Android emulators in up to 6 s.
    static let startPathWait: Duration = .seconds(8)
    /// How long a search that found no path is taken at its word. The
    /// bundle's own findings last one to ten minutes, and a network can come
    /// to carry a direct path without the device seeing it change. After
    /// this long a start waits again, if it comes within the time the
    /// engine has had since it last began to look.
    static let findingLifetime: Duration = .seconds(600)
    /// Reads media on the app's own stack: ``DirectConnectionsSample/take``.
    typealias Sample = @Sendable (URLRequest, _ maxBytes: Int64, _ maxMilliseconds: Int64) async
        -> DirectConnectionsSample.Result?

    let pair: Pair
    /// The newest status, for logs and for the screens that show the path.
    private(set) var status: SiloDirect.Status?
    /// The server refused the last enrollment because the account holds the
    /// most devices it may. Cleared by the next enrollment that succeeds.
    private(set) var deviceLimitReached = false
    /// The server refused the last enrollment for a reason another try does
    /// not change (``refusalCodes``). Cleared by the next enrollment that
    /// succeeds. The bundle forgets a refusal at every capability document,
    /// so a client that held its engine up would ask the server again each
    /// time the app returns.
    private var enrollmentRefused = false
    /// The account's Connection path on this device. The engine is handed
    /// it with every capability document and at each change.
    private(set) var connectionPath: DirectConnectionPath
    /// The Connection path of the device's last enrollment in this launch:
    /// what the server plans by. Nil until one succeeds.
    private(set) var enrolledPath: DirectConnectionPath?
    /// The Connection path of the ticket the engine holds, as far as this
    /// client knows: the one it last took. Nil from a change of the
    /// Connection path, and from this client's answer to the engine's
    /// asking for another, until the engine takes one; a status that
    /// carries the asking counts as without one already. That counts a
    /// ticket under renewal as gone, though the engine still holds it. The
    /// status of a Direct-only client does not say whether it is enrolled.
    private var ticketPath: DirectConnectionPath?

    /// The server's capability document says Direct is usable here.
    var isOffered: Bool {
        status.map { $0.adviceReason != .capabilityUnavailable } ?? false
    }

    private let engine: any DirectConnectionsEngine
    private let server: any DirectConnectionsServer
    /// The login session to call the server with now: nil when the account
    /// in use is no longer this pair's, or when no profile is selected.
    private let currentAuth: @MainActor () async -> CapturedOrdinaryRequestAuth?
    private let sleep: @Sendable (Duration) async throws -> Void
    private let sample: Sample
    private let now: @Sendable () -> SuspendingClock.Instant
    private let wallNow: @Sendable () -> ContinuousClock.Instant
    private let startPathWait: Duration
    private let appIsActive: @MainActor () -> Bool
    private let appIsInBackground: @MainActor () -> Bool
    /// Whether the regular path is the better one on the network in use: it
    /// measured much faster (``DirectRouteComparison``), or playback kept
    /// stalling on the direct one (``DirectStallStore``).
    private let prefersRegularPath: @MainActor () -> Bool
    private var observer: Task<Void, Never>?
    /// Keeps the engine up while the app is in use. Nil keeps none up.
    private var lifetime: DirectEngineLifetime?
    private var pathSearch = PathSearch()
    /// The last hand-over of the Local route's state to the engine
    /// (``setLocalRoute(_:)``).
    private var localRouteSend: Task<Void, Never>?
    /// Each refresh reads the account token and updates every gateway route
    /// only after the preceding refresh has finished its writes.
    private var authorizationSend: Task<Void, Never>?
    /// The actions already started, so a status change does not start one
    /// twice. An ID leaves when its action leaves the status.
    private var startedActions: Set<String> = []
    /// The answers in progress, by action ID.
    private var answers: [String: Task<Void, Never>] = [:]
    /// An enrollment request was sent by this client.
    private var sentEnrollment = false
    /// The engine has taken a ticket: the server enrolled this device, so it
    /// is a server that knows `media_transport`. One that does not refuses a
    /// start or replan that names it.
    private var hasTicket = false
    /// One plan open on this client.
    private struct OpenPlan {
        let route: SiloDirect.PlanRoute
        /// The media URL and stream headers of the plan as the server sent
        /// it: what a regular sample reads on the app's own stack.
        let media: (url: String, headers: [String: String])?
        /// The access token the gateway sends for the route now.
        var bearer: String
        /// The player that holds the plan, told of each action raised for it.
        var player: (@MainActor (PlaybackPlanAction) -> Void)?
    }

    /// The plans open on this client, by the ID the app holds for each.
    private var openPlans: [UUID: OpenPlan] = [:]
    /// The plans a player was already told about, by action ID.
    private var toldPlans: [String: Set<String>] = [:]
    /// The plans of a `reopen_plans` action already declined, by action ID.
    private var declinedPlans: [String: Set<String>] = [:]
    /// The open plans that play while the app is in the background.
    private var backgroundPlans: Set<UUID> = []
    /// Rises each time the gateway routes took a new access token, so a
    /// player whose media request was refused can tell whether to retry.
    private(set) var authorizationGeneration = 0
    /// Sign-out has begun. Withdrawing the enrollment makes the engine ask to
    /// enroll again, and answering that would undo the withdrawal, so from
    /// here on no action is answered.
    private var isEnding = false
    private var isClosed = false

    private nonisolated static let logger = Logger(subsystem: "org.siloserver.silo", category: "direct.connections")

    init(
        pair: Pair,
        engine: any DirectConnectionsEngine,
        server: any DirectConnectionsServer,
        connectionPath: DirectConnectionPath = .automatic,
        currentAuth: @escaping @MainActor () async -> CapturedOrdinaryRequestAuth?,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sample: @escaping Sample = { await DirectConnectionsSample.take($0, maxBytes: $1, maxMilliseconds: $2) },
        now: @escaping @Sendable () -> SuspendingClock.Instant = { SuspendingClock().now },
        wallNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
        startPathWait: Duration = DirectConnectionsCoordinator.startPathWait,
        engineRenewal: Duration? = nil,
        appIsActive: @escaping @MainActor () -> Bool = { true },
        appIsInBackground: @escaping @MainActor () -> Bool = { false },
        prefersRegularPath: @escaping @MainActor () -> Bool = { false }
    ) {
        self.pair = pair
        self.connectionPath = connectionPath
        self.engine = engine
        self.server = server
        self.currentAuth = currentAuth
        self.sleep = sleep
        self.sample = sample
        self.now = now
        self.wallNow = wallNow
        self.startPathWait = startPathWait
        self.appIsActive = appIsActive
        self.appIsInBackground = appIsInBackground
        self.prefersRegularPath = prefersRegularPath
        let statuses = engine.statuses()
        observer = Task { [weak self] in
            for await status in statuses {
                guard let self, !Task.isCancelled else { return }
                self.apply(status)
            }
        }
        guard let engineRenewal else { return }
        lifetime = DirectEngineLifetime(engine: engine, every: engineRenewal, sleep: sleep) { [weak self] in
            await self?.wantsEngine() ?? false
        }
    }

    // MARK: - Inputs

    /// Hands the engine a capability document as fetched. A document that
    /// says Direct is unusable here leaves every advice regular.
    func setCapability(_ document: Data) async {
        do {
            try await engine.setCapability(String(decoding: document, as: UTF8.self))
        } catch {
            Self.logger.notice("capability not taken: \(Self.describe(error), privacy: .public)")
        }
    }

    func setConnectionPath(_ path: DirectConnectionPath) async {
        // The engine drops its ticket at a change of path and asks for one
        // made with the new path.
        if path != connectionPath { ticketPath = nil }
        connectionPath = path
        await engine.setConnectionPath(path.engineValue)
    }

    /// Tells the engine whether the Local route is in use. The calls reach
    /// it in the order they were made here, so it ends with the state named
    /// last, whichever task named it.
    func setLocalRoute(_ active: Bool) async {
        let (earlier, engine) = (localRouteSend, engine)
        let send = Task {
            await earlier?.value
            await engine.setLocalRoute(active)
        }
        localRouteSend = send
        await send.value
    }

    /// How long ``waitUntilEnrolled(with:)`` waits.
    static let enrollmentWait: Duration = .seconds(3)

    /// Waits until the server holds an enrollment made with `path`, for at
    /// most ``enrollmentWait``. The engine asks to enroll again when the
    /// path changes, and the server plans by the enrollment it holds, so a
    /// start sent before that lands is still planned for the old path. A
    /// client that never enrolled has nothing to wait for.
    func waitUntilEnrolled(with path: DirectConnectionPath) async {
        guard sentEnrollment else { return }
        let clock = ContinuousClock()
        let deadline = clock.now + Self.enrollmentWait
        while !isClosed, !isEnding, enrolledPath != path, clock.now < deadline {
            guard (try? await sleep(.milliseconds(100))) != nil else { return }
        }
    }

    func noteIntent(_ intent: SiloDirect.Intent) async {
        guard !isClosed else { return }
        await engine.noteIntent(intent)
    }

    // MARK: - The engine's lifetime

    /// Whether the engine has a use now, as far as the status says: the app
    /// is in use, Direct is usable here, the server did not refuse the
    /// device, the device is not on its Local route, and it is not in Low
    /// Power Mode, where the bundle starts nothing ahead of need.
    private var hasUseForEngine: Bool {
        guard !isClosed, !isEnding, !enrollmentRefused, appIsActive(), let status, !status.lowPower else { return false }
        switch status.adviceReason {
        case .localRoute, .capabilityUnavailable, .deviceLimit, .sessionExpired: return false
        default: return true
        }
    }

    /// Whether the engine should be up now: it has a use, and a session of
    /// the account can answer what it asks. A client that waits to be closed
    /// after another account came into use stays idle.
    private func wantsEngine() async -> Bool {
        guard hasUseForEngine, await currentAuth() != nil else { return false }
        return !isClosed && !isEnding
    }

    /// The app opened or came back, or Direct became usable: the engine
    /// comes up now, not at the next renewal of its hold.
    func bringEngineUp() async {
        await lifetime?.renew()
    }

    /// The device moved to another network, where the engine looks for a
    /// path afresh.
    func networkChanged() {
        pathSearch.startOver(at: now())
    }

    /// Another profile of the account came into use under this client.
    func profileChanged() {
        pathSearch.startOver(at: now())
    }

    // MARK: - Plans

    /// What a start or replan names as its transport, read when its body is
    /// encoded.
    ///
    /// `onlyDirect` says the device may play nothing but the direct path
    /// now: its account is set to Direct only, and its Local route is not in
    /// use (contract v1, step 7.5).
    func transportAdvice(_ choice: PlaybackTransportChoice,
                         onlyDirect: Bool = false) async -> PlaybackTransportAdvice {
        guard !isClosed, !isEnding else { return .unspecified }
        switch choice {
        case .fixed(let transport):
            return named(transport)
        case .recovery(let planID, let current):
            // Read from the engine: the status the stream delivered can
            // trail it by a turn.
            for action in await currentActions() {
                switch action {
                case .stopDirectOnly(let stop) where stop.planID == planID:
                    return .stop
                // A player holds a slow path's replan while its buffer lasts.
                // Direct only, chosen meanwhile, leaves no path to name.
                case .replan(let replan) where replan.planID == planID && !(onlyDirect && replan.reason == .udpSlow):
                    return named(replan.mediaTransport == .direct ? .direct : .regular)
                default:
                    continue
                }
            }
            // The plan's own transport. A regular plan on a device that may
            // play only the direct path lost the Local route it played on,
            // and has no regular path to be replaced on: its recovery asks as
            // a start does, for the direct path or to stop.
            guard onlyDirect, current == .regular else { return named(current) }
            return await advised()
        case .advised:
            return await advised(waitsForPath: true)
        case .advisedNow:
            return await advised()
        }
    }

    /// Whether an Automatic device takes the regular path because it is the
    /// better one on the network in use.
    private var takesRegularPath: Bool { connectionPath == .automatic && prefersRegularPath() }

    /// The engine's advice for a request made now. With `waitsForPath`, on
    /// an Automatic device, advice that is regular only because the engine
    /// has no path yet is asked for again once the path is up
    /// (``waitForStartPath()``).
    ///
    /// Where a speed test found the regular path much faster, an Automatic
    /// device takes that one, and waits for no other.
    private func advised(waitsForPath: Bool = false) async -> PlaybackTransportAdvice {
        if takesRegularPath { return named(.regular) }
        do {
            // On a Direct-only device this can wait for enrollment and a
            // path. Cancelling the caller's task ends the wait.
            var advice = try await engine.mediaTransport()
            if waitsForPath, connectionPath == .automatic, !advice.stop, advice.mediaTransport != .direct,
               Self.lacksOnlyThePath(advice.reason), try await waitForStartPath() {
                advice = try await engine.mediaTransport()
            }
            if advice.stop { return .stop }
            // The network can have changed during the wait.
            if advice.mediaTransport == .direct, !takesRegularPath { return .transport(.direct) }
        } catch is CancellationError {
            // The caller checks for cancellation and sends nothing.
            return .unspecified
        } catch {
            Self.logger.notice("no transport advice: \(Self.describe(error), privacy: .public)")
            // Without advice a Direct-only device has no path it may use.
            if connectionPath == .directOnly { return .stop }
        }
        return named(.regular)
    }

    // MARK: The engine's search for a path
    //
    // An Automatic device takes the direct path whenever the engine finds
    // one, so a start that asks while it is still looking waits for it. What
    // that wait knows of the search is in this section and nowhere else: a
    // `mediaTransport()` that waited out the search itself would replace it,
    // and no caller would change.

    /// The engine's search for a direct path, as its status shows it.
    struct PathSearch {
        /// When the search the engine is on began: it runs, and all it
        /// lacks is the path (``lacksOnlyThePath(_:)``, or the advice of a
        /// Direct-only client without one), or the bundle holds the path
        /// unfit for a time. Nil while it is off, has the direct path, or
        /// advises the regular one for a reason no search changes. It runs
        /// on through a change of the Connection path: an engine on Direct
        /// only looks as one on Automatic does. The clock stands still
        /// while the device sleeps.
        private var began: SuspendingClock.Instant?
        /// The search the engine is on met a finding of the bundle's that
        /// rules the path out (``rulesOutThePath(_:)``). Such a search is
        /// not waited on, whether the finding has lapsed since or not. The
        /// next search starts clean.
        private var metFinding = false
        /// The engine's state at the last status. The stream keeps only the
        /// newest status, so a stop and the start after it can arrive as
        /// one: an engine seen active and then starting stopped in between,
        /// at a time this search cannot know.
        private var lastEngine: SiloDirect.EngineState?
        /// The engine, as last seen on this search, was enrolled and had
        /// only its path left to confirm. The advice of an Automatic device
        /// says whether it is enrolled. A Direct-only client's does not,
        /// and the client says whether it holds a ticket.
        private var couldLook = false
        /// When the search found no path: a start waited its time out, the
        /// engine stopped after looking that long with nothing else left to
        /// do, or the bundle found that the network blocks UDP. That stands
        /// for ``findingLifetime``, or until the engine has the direct
        /// path, the network changes, the server comes to offer Direct to
        /// the account, or another profile comes into use. Another account
        /// has another client, and so another search. A capability document
        /// that changes nothing leaves it standing: one is read at every
        /// return to the foreground, and a network without a direct path
        /// would hold a start after each. It is kept by the wall's clock:
        /// a device that slept through the lifetime wakes without it.
        private var foundNothingAt: ContinuousClock.Instant?
        /// Counts the times the engine was given its time again
        /// (``startOver(at:)``).
        private(set) var round = 0
        /// Whether the server offered Direct to the account at the last
        /// status.
        private var offered: Bool?

        /// How much of `limit` the engine still has at `now` to find a path,
        /// or nil when it has had its time.
        func timeLeft(at now: SuspendingClock.Instant, wall: ContinuousClock.Instant, of limit: Duration) -> Duration? {
            if let foundNothingAt, wall - foundNothingAt < DirectConnectionsCoordinator.findingLifetime { return nil }
            if metFinding { return nil }
            let left = limit - (began.map { now - $0 } ?? .zero)
            return left > .zero ? left : nil
        }

        /// - Parameter holdsTicket: Whether the client knows its engine to
        ///   hold a ticket. Read only for a Direct-only client's status.
        mutating func follow(_ status: SiloDirect.Status, holdsTicket: Bool, at now: SuspendingClock.Instant,
                             wall: ContinuousClock.Instant, limit: Duration) {
            let isOffered = status.adviceReason != .capabilityUnavailable
            if offered == false, isOffered { startOver(at: now) }
            offered = isOffered
            if status.facts.contains(.udpBlocked) { foundNothingAt = wall }
            let isRunning = status.engine == .starting || status.engine == .active
            if lastEngine == .active, status.engine == .starting {
                // How long the old search ran is not known, so it leaves no
                // finding.
                end(stopped: false, at: now, wall: wall, limit: limit)
            }
            lastEngine = status.engine
            // A Direct-only client is advised the direct path whether or not
            // it has one, and whether or not it is enrolled: the advice
            // alone is no path found, and without the path its engine lacks
            // the path or the ticket, as an Automatic device's can.
            let hasPath = status.advice == .direct && status.path == .direct
            let isDirectOnlyWithoutPath = status.advice == .direct && !hasPath
            // The bundle holds a lost or slow path unfit for a time and
            // advises the regular one meanwhile. That time is the search's:
            // it does not begin again when the hold ends.
            let isHeldUnfit = status.adviceReason == .directUnavailable || status.adviceReason == .udpSlow
            let isSearching = isDirectOnlyWithoutPath || isHeldUnfit
                || DirectConnectionsCoordinator.lacksOnlyThePath(status.adviceReason)
            if hasPath {
                // A path found ends the search, and the finding with it.
                end(stopped: false, at: now, wall: wall, limit: limit)
                foundNothingAt = nil
            } else if isRunning, isSearching {
                if began == nil {
                    began = now
                    metFinding = false
                }
                // Under a hold the engine may well have its path, so a stop
                // there says nothing of a search that found none.
                couldLook = isDirectOnlyWithoutPath ? holdsTicket : status.adviceReason == .pathUnconfirmed
                if DirectConnectionsCoordinator.rulesOutThePath(status.facts) { metFinding = true }
            } else {
                end(stopped: !isRunning, at: now, wall: wall, limit: limit)
            }
        }

        /// The search ends: the engine stopped, or advises the regular path
        /// for a reason that is not the search's to change. Only an engine
        /// that stopped after it could look, and did for its whole time,
        /// found nothing.
        private mutating func end(stopped: Bool, at now: SuspendingClock.Instant, wall: ContinuousClock.Instant,
                                  limit: Duration) {
            if stopped, couldLook, let began, now - began >= limit { foundNothingAt = wall }
            began = nil
            couldLook = false
            metFinding = false
        }

        /// A start waited out the engine's time.
        mutating func ranOut(at wall: ContinuousClock.Instant) { foundNothingAt = wall }

        /// The engine gets its time again from `now`: what it found, or how
        /// long it has looked, says nothing of the search from here on.
        mutating func startOver(at now: SuspendingClock.Instant) {
            foundNothingAt = nil
            metFinding = false
            if began != nil { began = now }
            round += 1
        }
    }

    /// Whether advice with `reason` is regular only until the engine is
    /// enrolled and has found its path. Any other reason is one the wait
    /// would not change: the Local route, a refusal, or what the bundle
    /// learned of this network (`udp_blocked`, `udp_slow`,
    /// `direct_unavailable`).
    fileprivate nonisolated static func lacksOnlyThePath(_ reason: SiloDirect.AdviceReason?) -> Bool {
        reason == .pathUnconfirmed || reason == .notEnrolled
    }

    /// Whether the bundle holds a finding that rules the direct path out
    /// for now. The advice of an Automatic device names such a finding as
    /// its reason once the device is enrolled. While it enrolls again, as
    /// a change of the Connection path makes it do, the reason is the
    /// missing enrollment and only the status's facts name the finding.
    fileprivate nonisolated static func rulesOutThePath(_ facts: [SiloDirect.Fact]) -> Bool {
        facts.contains { $0 == .udpBlocked || $0 == .udpSlow || $0 == .directUnavailable }
    }

    /// Waits for the direct path a start lacks, and says whether the engine
    /// now advises it. The wait ends ``startPathWait`` after the engine
    /// began to look, and at once when the advice turns regular for another
    /// reason or the bundle finds the path unfit (``rulesOutThePath(_:)``).
    /// A search that met such a finding earlier is not waited on at all.
    /// Cancelling the caller's task ends it with that error.
    ///
    /// Nothing is waited for with the app in the background, where the
    /// bundle runs no engine for a plan that is not playing over it: a start
    /// made there, as an autoplay under Picture in Picture, goes out at
    /// once, and a wait the app leaves ends without a finding.
    private func waitForStartPath() async throws -> Bool {
        let asked = now()
        guard !appIsInBackground(),
              let left = pathSearch.timeLeft(at: asked, wall: wallNow(), of: startPathWait) else { return false }
        let round = pathSearch.round
        // A start is a committed play, which the bundle is told of (contract
        // v1, step 5). It is told here as well: not every start follows a
        // press the player reports, and a parked engine looks for no path
        // until it hears of one.
        await engine.noteIntent(.play)
        while !isClosed, !isEnding {
            // Read from the engine: the status the stream delivered can
            // trail it by a turn.
            guard let current = (try? await engine.status()) ?? status else { return false }
            if current.advice == .direct {
                Self.logger.notice(
                    "automatic: the start waited \((self.now() - asked).wholeMilliseconds, privacy: .public) ms for the direct path")
                return true
            }
            // The device can move to a network whose regular path is much
            // faster, where the start takes that one whatever comes up.
            guard Self.lacksOnlyThePath(current.adviceReason), !Self.rulesOutThePath(current.facts),
                  !appIsInBackground(), !takesRegularPath else { return false }
            guard now() - asked < left else {
                // Another network or profile during the wait gave the
                // engine its time again. This start waits no longer than it
                // was going to, and that search is not over.
                if pathSearch.round == round { pathSearch.ranOut(at: wallNow()) }
                Self.logger.notice(
                    "automatic: no direct path after \((self.now() - asked).wholeMilliseconds, privacy: .public) ms, the start takes the regular path")
                return false
            }
            try await sleep(.milliseconds(100))
        }
        return false
    }

    /// The member is named only to a server known to take it. One that does
    /// not know it refuses the whole request.
    private func named(_ transport: PlaybackMediaTransport) -> PlaybackTransportAdvice {
        hasTicket ? .transport(transport) : .unspecified
    }

    private func currentActions() async -> [SiloDirect.Action] {
        (try? await engine.status())?.actions ?? status?.actions ?? []
    }

    /// Opens a plan as the server sent it, with the account's access token:
    /// the gateway sends it on a Direct plan's media requests, so the player
    /// attaches nothing to them. Nil when no session of the account can give
    /// a token now.
    ///
    /// Throws ``PlaybackPlanNotRunnable`` for a Direct plan the direct path
    /// cannot carry, and ``DirectOnlyUnavailable`` when the device is set to
    /// Direct only.
    func openPlan(_ plan: Data) async throws -> OpenedPlaybackPlan? {
        guard !isClosed, !isEnding else { throw DirectConnectionsClosed() }
        // The token now, not the one the playback session started with.
        let bearer = await currentAuth()?.accessToken
        guard !isClosed, !isEnding else { throw DirectConnectionsClosed() }
        guard let bearer, !bearer.isEmpty else { return nil }
        let facts = Self.facts(ofPlan: plan)
        let route: SiloDirect.PlanRoute
        do {
            route = try await engine.openPlan(plan, authorization: MediaAuthorization(bearer: bearer))
        } catch {
            guard !isClosed, !isEnding else { throw DirectConnectionsClosed() }
            guard (error as? SiloDirectError)?.code == .planNotRunnable else { throw error }
            throw await declineActions(ofUnopenedPlan: facts.planID)
        }
        // An open can finish while sign-out is withdrawing the enrollment,
        // or after closing the engine has already retired every route.
        guard !isClosed, !isEnding else {
            if !isClosed { await engine.closePlan(route) }
            throw DirectConnectionsClosed()
        }
        let id = UUID()
        openPlans[id] = OpenPlan(route: route, media: facts.media, bearer: bearer)
        let usesGateway = route.executor == .gateway
        if usesGateway {
            // A rotation while the engine opened this route may have missed it.
            _ = await refreshAuthorization()
        } else {
            await lifetime?.regularPlanOpened()
        }
        guard !isClosed, !isEnding, openPlans[id] != nil else {
            await closePlan(id)
            throw DirectConnectionsClosed()
        }
        Self.logger.info(
            "plan opened: executor=\(route.executor.rawValue, privacy: .public) transport=\(route.mediaTransport.rawValue, privacy: .public)")
        return OpenedPlaybackPlan(plan: route.plan, route: PlaybackPlanRoute(
            id: id, planID: route.planID, usesGateway: usesGateway,
            mediaTransport: route.mediaTransport == .direct ? .direct : .regular,
            requiresHTTP11: route.requireHTTP11,
            gatewayTokens: usesGateway ? PlaybackGatewayURL.tokens(inPlan: route.plan) : []))
    }

    /// How long a plan listed for reopening waits here for the direct path
    /// before it is opened. The engine starts again when the app returns to
    /// the foreground, and an open of a listed plan waits for the path only
    /// as long as the engine's own readiness budget, which a path that takes
    /// about that long to set up misses. Waiting here first gives it twice
    /// the time; a plan that still cannot open is replanned.
    static let reopenPathWait: Duration = .seconds(3)

    /// Opens again a plan the engine listed after the gateway moved
    /// (`reopen_plans`), once the direct path is up or ``reopenPathWait`` has
    /// passed.
    func reopenPlan(_ plan: Data) async throws -> OpenedPlaybackPlan? {
        _ = await waitForDirectPath(Self.reopenPathWait)
        return try await openPlan(plan)
    }

    /// A plan that did not open belongs to no route, and the engine has
    /// already listed what to do about it. The caller does it (a regular
    /// replan or start, or a stop), so that plan's actions are retired here,
    /// unless an earlier open of the same plan is still held: its player
    /// answers them. Returns the error that says which was asked.
    private func declineActions(ofUnopenedPlan planID: String?) async -> Error {
        var stops = false
        for action in await currentActions() {
            switch action {
            case .replan(let replan) where replan.planID == planID && !holds(replan.planID):
                break
            case .stopDirectOnly(let stop) where stop.planID == planID:
                stops = true
                if holds(stop.planID) { continue }
            default:
                continue
            }
            try? await engine.dismissAction(action.id, planID: nil)
        }
        return stops ? DirectOnlyUnavailable() : PlaybackPlanNotRunnable()
    }

    private func holds(_ planID: String) -> Bool {
        openPlans.values.contains { $0.route.planID == planID }
    }

    #if DEBUG
    /// Registration happens after the engine returns and before the open waits for authorization.
    func holdsPlanForTesting(_ planID: String) -> Bool { holds(planID) }
    #endif

    /// The ID, and the media URL and stream headers, of a plan as the server
    /// sent it.
    private nonisolated static func facts(
        ofPlan plan: Data
    ) -> (planID: String?, media: (url: String, headers: [String: String])?) {
        guard let object = try? JSONSerialization.jsonObject(with: plan) as? [String: Any] else { return (nil, nil) }
        let planID = object["plan_id"] as? String
        guard let stream = object["stream"] as? [String: Any],
              let url = stream["url"] as? String, !url.isEmpty else { return (planID, nil) }
        return (planID, (url, stream["headers"] as? [String: String] ?? [:]))
    }

    /// Ends one open. The route's loopback URLs stop working at once.
    func closePlan(_ id: UUID) async {
        guard let open = openPlans.removeValue(forKey: id) else { return }
        await moveBackgroundMedia(from: id, to: nil)
        await engine.closePlan(open.route)
        Self.logger.info("plan closed: executor=\(open.route.executor.rawValue, privacy: .public)")
        // A plan listed for reopening that nobody holds any more is declined.
        if !isClosed, !isEnding, let status { tellPlayers(status.actions) }
    }

    /// Names the player that holds an open plan. It is told of each action
    /// the engine raises for the plan, once, starting with any that waits.
    func setPlayer(of id: UUID, _ player: @escaping @MainActor (PlaybackPlanAction) -> Void) {
        guard openPlans[id] != nil else { return }
        openPlans[id]?.player = player
        if let status { tellPlayers(status.actions) }
    }

    /// Which open plan plays while the app is in the background (audio, or
    /// Picture in Picture): `new` does from now on and `old` no longer does.
    /// The gateway stays up in the background only while a plan plays there,
    /// so a player that moves from one plan to the next names both in one
    /// call: the claim is never dropped in between.
    func moveBackgroundMedia(from old: UUID?, to new: UUID?) async {
        let claimed = !backgroundPlans.isEmpty
        if let new, openPlans[new] != nil { backgroundPlans.insert(new) }
        if let old, old != new { backgroundPlans.remove(old) }
        if claimed != !backgroundPlans.isEmpty { await engine.setBackgroundMedia(!claimed) }
    }

    /// Store notifications can arrive out of order. Read the token inside
    /// the same queue that updates the engine, including for a newly opened
    /// route and a player retrying a refused request.
    func refreshAuthorization() async -> Int {
        let earlier = authorizationSend
        let send = Task {
            await earlier?.value
            await self.sendCurrentAuthorization()
        }
        authorizationSend = send
        await send.value
        return authorizationGeneration
    }

    private func sendCurrentAuthorization() async {
        // A route opened during the read may already have a newer token.
        // Its own refresh follows this one.
        let routes = openPlans.filter { $0.value.route.executor == .gateway }
        guard !isClosed, !isEnding, !routes.isEmpty,
              let bearer = await currentAuth()?.accessToken, !bearer.isEmpty else { return }
        var changed = false
        for (id, open) in routes where open.bearer != bearer {
            guard !isClosed, !isEnding else { return }
            guard openPlans[id] != nil else { continue }
            do {
                try await engine.updateAuthorization(open.route, MediaAuthorization(bearer: bearer))
                guard openPlans[id] != nil else { continue }
                openPlans[id]?.bearer = bearer
                changed = true
            } catch {
                // `stale`: a newer open replaced the route, or it has ended.
            }
        }
        if changed, !isClosed, !isEnding { authorizationGeneration += 1 }
    }

    // MARK: - Status

    private func apply(_ status: SiloDirect.Status) {
        guard !isClosed, !isEnding else { return }
        if Self.summary(of: status) != self.status.map(Self.summary) {
            Self.logger.info("status: \(Self.summary(of: status), privacy: .public)")
        }
        let hadUse = hasUseForEngine
        self.status = status
        // An open `enroll` action is the engine asking for a ticket: the
        // one it has may no longer count, from this status on and not only
        // from this client's answer.
        let asksForTicket = status.actions.contains { if case .enroll = $0 { true } else { false } }
        pathSearch.follow(status, holdsTicket: ticketPath == connectionPath && !asksForTicket,
                          at: now(), wall: wallNow(), limit: startPathWait)
        if !hadUse, hasUseForEngine { Task { await self.bringEngineUp() } }
        let current = Set(status.actions.map(\.id))
        startedActions.formIntersection(current)
        toldPlans = toldPlans.filter { current.contains($0.key) }
        declinedPlans = declinedPlans.filter { current.contains($0.key) }
        for action in status.actions where !startedActions.contains(action.id) {
            switch action {
            case .enroll(let enroll):
                start(action.id) { await self.answer(enroll) }
            case .refreshCapability(let refresh):
                start(action.id) { await self.answer(refresh) }
            case .regularSample(let sample):
                start(action.id) { await self.answer(sample) }
            default:
                // The plan actions go to the players below. A type a later
                // bundle adds is skipped.
                continue
            }
        }
        tellPlayers(status.actions)
    }

    /// Hands each plan action to the player that holds its plan, once. An
    /// action whose plan has no player yet waits for ``setPlayer(of:_:)``.
    private func tellPlayers(_ actions: [SiloDirect.Action]) {
        for action in actions {
            switch action {
            case .replan(let replan):
                // Only a slow path still serves the plan. Requests on a lost
                // one hang.
                tellPlayer(of: replan.planID, replan.reason == .udpSlow ? .leaveSlowPath : .replan, for: action.id)
            case .stopDirectOnly(let stop):
                tellPlayer(of: stop.planID, .stop, for: action.id)
            case .reopenPlans(let reopen):
                for planID in reopen.planIDs {
                    if holds(planID) {
                        tellPlayer(of: planID, .reopen, for: action.id)
                    } else if declinedPlans[action.id, default: []].insert(planID).inserted {
                        // Its player closed it, while the app was away or
                        // after it was told: nothing resumes it.
                        Task { try? await self.engine.dismissAction(action.id, planID: planID) }
                    }
                }
            default:
                continue
            }
        }
    }

    private func tellPlayer(of planID: String, _ action: PlaybackPlanAction, for actionID: String) {
        guard toldPlans[actionID]?.contains(planID) != true,
              let player = openPlans.values.first(where: { $0.route.planID == planID && $0.player != nil })?.player
        else { return }
        toldPlans[actionID, default: []].insert(planID)
        player(action)
    }

    /// Starts the answer to an action once, and keeps it so sign-out can end
    /// it before it withdraws.
    private func start(_ id: String, _ answer: @escaping @MainActor () async -> Void) {
        startedActions.insert(id)
        answers[id] = Task {
            await answer()
            self.answers[id] = nil
        }
    }

    /// The parts of a status worth a log line. None is a secret: no ticket,
    /// key or URL is in a status.
    private nonisolated static func summary(of status: SiloDirect.Status) -> String {
        let facts = status.facts.map(\.rawValue).joined(separator: ",")
        let actions = status.actions.map(actionName).joined(separator: ",")
        return "engine=\(status.engine.rawValue) path=\(status.path.rawValue) advice=\(status.advice.rawValue)"
            + " reason=\(status.adviceReason.rawValue) facts=[\(facts)] actions=[\(actions)]"
    }

    private nonisolated static func actionName(_ action: SiloDirect.Action) -> String {
        switch action {
        case .enroll: return "enroll"
        case .refreshCapability: return "refresh_capability"
        case .replan: return "replan"
        case .stopDirectOnly: return "stop_direct_only"
        case .regularSample: return "regular_sample"
        case .reopenPlans: return "reopen_plans"
        default:
            // A later bundle can add a case; today this is `.unknown`.
            if case .unknown(let unknown) = action { return unknown.type }
            return "unknown"
        }
    }

    // MARK: - Actions

    /// Enrolls the device with the node key and connection path the action
    /// names, then answers the action with the ticket or the problem code.
    private func answer(_ action: SiloDirect.Enroll) async {
        guard !isEnding else { return }
        // The reason is for this log only; it never goes to the server.
        Self.logger.info("enroll asked: \(action.reason, privacy: .public)")
        ticketPath = nil
        guard let auth = await currentAuth() else {
            // No session of this account can call now. The bundle asks again
            // after its own back-off.
            await fail(action, code: "")
            return
        }
        guard !isEnding else { return }
        // From here the server may hold an enrollment, whatever becomes of
        // the request or its ticket.
        sentEnrollment = true
        let enrollment: APIv2DirectConnectionEnrollment
        do {
            enrollment = try await server.enroll(
                nodeKey: action.nodeKey, connectionPath: action.connectionPath.rawValue, auth: auth)
        } catch {
            guard !isEnding else { return }
            let code = Self.problemCode(of: error)
            Self.logger.notice("enrollment refused: \(Self.describe(error), privacy: .public)")
            if code == Self.deviceLimitCode { deviceLimitReached = true }
            if Self.refusalCodes.contains(code) { enrollmentRefused = true }
            await fail(action, code: code)
            return
        }
        guard !isEnding else { return }
        deviceLimitReached = false
        enrollmentRefused = false
        do {
            try await engine.setTicket(
                enrollID: action.enrollID, ticket: enrollment.ticket,
                expiresAtUnixMs: Int64((enrollment.expiresAt.timeIntervalSince1970 * 1000).rounded(.down)))
            hasTicket = true
            enrolledPath = DirectConnectionPath(rawValue: action.connectionPath.rawValue)
            ticketPath = enrolledPath
            Self.logger.info("enrolled")
        } catch let error as SiloDirectError where error.code == .stale || error.code == .closed {
            // A newer enroll action replaced this one, or the client closed:
            // there is nothing left to answer.
        } catch {
            Self.logger.notice("ticket not taken: \(Self.describe(error), privacy: .public)")
            await fail(action, code: "")
        }
    }

    private func fail(_ action: SiloDirect.Enroll, code: String) async {
        do {
            try await engine.enrollFailed(enrollID: action.enrollID, code: code)
        } catch {
            // `stale` or `closed`: the action is already gone.
        }
    }

    /// Coordination stopped on a `409`: refetches the capability document,
    /// which is the call that satisfies the action.
    private func answer(_ action: SiloDirect.RefreshCapability) async {
        Self.logger.info(
            "capability refetch asked: \(action.operation, privacy: .public) answered \(action.status, privacy: .public)")
        var delays = Self.capabilityRetryDelays.makeIterator()
        while !isClosed, !(await refreshCapability()) {
            guard let delay = delays.next(), (try? await sleep(delay)) != nil else { return }
        }
    }

    /// Fetches the capability document and hands it to the engine. False
    /// when no document was fetched.
    @discardableResult
    func refreshCapability() async -> Bool {
        guard !isClosed, let auth = await currentAuth() else { return false }
        do {
            let document = try await server.capabilityDocument(auth: auth)
            await setCapability(document)
            return true
        } catch {
            Self.logger.notice("capability not fetched: \(Self.describe(error), privacy: .public)")
            return false
        }
    }

    /// A Direct play runs slower than its plan needs: reads the same media
    /// once on the app's own stack, and gives the engine the result to
    /// compare. A read that measured nothing is reported as failed, never as
    /// a number.
    private func answer(_ action: SiloDirect.RegularSample) async {
        let reading = await regularReading(for: action)
        do {
            if let reading {
                try await engine.recordReading(reading)
            } else {
                try await engine.sampleFailed(sampleID: action.sampleID)
            }
        } catch {
            // `stale`: the sample was retired, as by a network change.
        }
    }

    private func regularReading(for action: SiloDirect.RegularSample) async -> SiloDirect.Reading? {
        guard !isEnding, let media = openPlans.values.first(where: { $0.route.planID == action.planID })?.media,
              let auth = await currentAuth(),
              // The plan's media on the saved address, with what a regular
              // media request carries. Never the gateway.
              let stream = StreamRequest.resolve(
                  rawURL: media.url, serverURL: auth.account.serverURL, additionalHeaders: media.headers,
                  accessToken: auth.accessToken, requiresHeaderAuthenticatedMedia: true, capturedAuth: auth),
              !PlaybackGatewayURL.isGateway(stream.url) else { return nil }
        var request = URLRequest(url: stream.url)
        AppleDeviceIdentity.current.applyHeaders(to: &request)
        for (field, value) in stream.headers { request.setValue(value, forHTTPHeaderField: field) }
        guard let result = await sample(request, action.maxBytes, action.maxMs),
              // The engine never moves a play to a regular path that is QUIC
              // too, so a reading whose protocol is unknown is no reading.
              let httpProtocol = Self.httpProtocol(result.networkProtocol) else { return nil }
        return SiloDirect.Reading(
            transport: .regular, kbps: result.bytes * 8 / result.milliseconds, bytes: result.bytes,
            ms: result.milliseconds,
            startedUnixMs: Int64((result.startedAt.timeIntervalSince1970 * 1000).rounded(.down)),
            lanes: 1, source: .sample, httpProtocol: httpProtocol,
            lowerBound: result.endedAtTimeLimit, sampleID: action.sampleID)
    }

    // MARK: - Speed test

    /// Whether **Test speed** measures the direct path too: the server
    /// offers Direct connections to the account.
    var measuresDirectSpeed: Bool { !isClosed && !isEnding && isOffered }

    /// Whether an automatic test can measure the direct path now. With
    /// `waits`, a path the engine is still looking for is given what is left
    /// of its time, and none where it already found nothing.
    func hasDirectPathToMeasure(waits: Bool) async -> Bool {
        guard measuresDirectSpeed, hasUseForEngine, let status else { return false }
        if status.path == .direct { return true }
        guard waits, !Self.rulesOutThePath(status.facts),
              let left = pathSearch.timeLeft(at: now(), wall: wallNow(), of: startPathWait) else { return false }
        return await waitForDirectPath(left)
    }

    /// How long a speed test waits for the direct path after the engine's
    /// own wait ended without one.
    static let probePathWait: Duration = .seconds(3)

    /// The loopback URL of one test download of `bytes` over the direct path
    /// (contract v1, step 10). It serves one GET, on which the gateway sends
    /// the account's token and the device ID, and stops working 10 s after
    /// this call. Throws ``DirectSpeedTestUnavailable`` when no direct path
    /// is ready, which is always so while the Local route is in use, and
    /// ``DirectSpeedTestNotStarted`` when the probe could not be asked for.
    ///
    /// The engine waits for a path itself, and from a parked engine that
    /// wait has ended a moment before the path came up. So after a first
    /// `not_ready` the test waits for the path once more and asks again.
    func openSpeedProbe(bytes: Int) async throws -> URL {
        do {
            do {
                return try await openProbe(bytes: bytes)
            } catch let error as SiloDirectError where error.code == .notReady {
                guard await waitForDirectPath(Self.probePathWait) else { throw error }
                return try await openProbe(bytes: bytes)
            }
        } catch let error as SiloDirectError {
            // Only `not_ready` says there is no direct path (contract v1,
            // step 10). Any other refusal says nothing of one, and neither
            // does a client that closed while the path was waited for.
            let foundNoPath = error.code == .notReady && !isClosed && !isEnding
            Self.logger.info(
                "direct speed test \(foundNoPath ? "unavailable" : "not started", privacy: .public): \(Self.describe(error), privacy: .public)")
            if foundNoPath { throw DirectSpeedTestUnavailable() }
            throw DirectSpeedTestNotStarted()
        }
    }

    /// One `OpenProbe`, with the account's token as it is now.
    private func openProbe(bytes: Int) async throws -> URL {
        guard !isClosed, !isEnding, let bearer = await currentAuth()?.accessToken, !bearer.isEmpty else {
            throw DirectSpeedTestNotStarted()
        }
        return try await engine.openProbe(
            sizeBytes: Int64(bytes), authorization: MediaAuthorization(bearer: bearer)).url
    }

    /// Whether the direct path came up within `limit`.
    private func waitForDirectPath(_ limit: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while !isClosed, !isEnding, status?.path != .direct, clock.now < deadline {
            guard (try? await sleep(.milliseconds(100))) != nil else { return false }
        }
        return !isClosed && !isEnding && status?.path == .direct
    }

    /// Tells the engine of a finished speed test, as it asks for every one:
    /// it sets a regular reading against the direct path's own rate. A
    /// regular test whose protocol is unknown is not told, for the reason a
    /// sample's is not (``regularReading(for:)``). A direct test read the
    /// loopback gateway, which speaks HTTP/1.1 whatever URLSession reports.
    func record(_ test: DirectSpeedTestReading) async {
        guard !isClosed, !isEnding, test.durationMs > 0,
              let httpProtocol = Self.httpProtocol(test.networkProtocol) ?? (test.path == .direct ? .h1 : nil)
        else { return }
        let reading = SiloDirect.Reading(
            transport: test.path == .direct ? .direct : .regular, kbps: Int64(test.kbps), bytes: Int64(test.bytes),
            ms: Int64(test.durationMs),
            startedUnixMs: Int64((test.startedAt.timeIntervalSince1970 * 1000).rounded(.down)),
            lanes: 1, source: test.manual ? .manual : .quick, httpProtocol: httpProtocol, lowerBound: test.lowerBound)
        do {
            try await engine.recordReading(reading)
        } catch {
            // `stale`: the test began before the network changed.
            Self.logger.info("speed reading not taken: \(Self.describe(error), privacy: .public)")
        }
    }

    /// URLSession's name for the negotiated protocol as the reading's value,
    /// or nil for one it does not name or this code does not know. Apple's
    /// stack cannot be pinned to a protocol, so the reading says which it got.
    nonisolated static func httpProtocol(_ name: String?) -> SiloDirect.Reading.HTTPProtocol? {
        guard let name = name?.lowercased() else { return nil }
        if name == "h3" || name.hasPrefix("h3-") { return .h3 }
        if name == "h2" { return .h2 }
        if name == "http/1.1" || name == "http/1.0" { return .h1 }
        return nil
    }

    // MARK: - Ending

    /// Whether the server may hold an enrollment of this device for the
    /// account. A lease lasts ten minutes and outlives the app, so one made
    /// before this launch counts: only a server whose capability document
    /// rules Direct out is known to hold none. Withdrawing nothing succeeds.
    private var mayHoldEnrollment: Bool {
        sentEnrollment || status?.adviceReason != .capabilityUnavailable
    }

    /// Stop admitting plans and answering actions in the same turn that
    /// detaches this client, before the shared withdrawal task starts.
    func beginSignOut() {
        isEnding = true
    }

    /// The first two parts of signing out, in the contract's order: withdraw
    /// the enrollment with the login session, then close the client. The
    /// caller discards the credentials after this returns.
    ///
    /// The withdrawal is profile-scoped on the server. With no profile
    /// selected it cannot be sent, and the server withdraws the enrollment
    /// itself when the session's logout reaches it.
    func signOut(expectedGeneration: UUID? = nil) async {
        guard !isClosed else { return }
        beginSignOut()
        // An enrollment still on its way would land after the withdrawal:
        // end it first, for as long as the withdrawal itself may take.
        let running = Array(answers.values)
        answers.removeAll()
        if !running.isEmpty {
            for answer in running { answer.cancel() }
            await Self.bounded(Self.withdrawalTimeout, sleep: sleep) {
                for answer in running { await answer.value }
            }
        }
        // A new login may have replaced the detached client's session while
        // its in-flight answers were ending. Never withdraw with that login.
        if mayHoldEnrollment, let auth = await currentAuth(), !isClosed,
           expectedGeneration == nil || auth.account.credentialGenerationID == expectedGeneration {
            let server = server
            await Self.bounded(Self.withdrawalTimeout, sleep: sleep) {
                do {
                    try await server.withdraw(auth: auth)
                } catch {
                    Self.logger.notice("withdrawal failed: \(Self.describe(error), privacy: .public)")
                }
            }
        }
        await close()
    }

    /// Closes the client. Its node key stays stored, so the same account on
    /// the same server finds it again. Closing twice does nothing.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        observer?.cancel()
        observer = nil
        lifetime?.end()
        lifetime = nil
        for answer in answers.values { answer.cancel() }
        answers.removeAll()
        openPlans.removeAll()
        backgroundPlans.removeAll()
        await engine.close()
        Self.logger.info("closed")
    }

    // MARK: - Helpers

    static let deviceLimitCode = "direct_device_limit"
    /// The problem codes of an enrollment the bundle takes as refused, and
    /// asks for no more until the next capability document (contract v1,
    /// step 4).
    static let refusalCodes: Set<String> = [deviceLimitCode, "capability_disabled", "permission_denied", "session_expired"]

    /// The problem code of a failed server call, or empty when the server
    /// gave none (no answer, or an answer that is not a problem document).
    nonisolated static func problemCode(of error: Error) -> String {
        if case APIv2Error.problem(let problem) = error { return problem.identifier }
        return ""
    }

    /// A failure in a form safe to log: a problem code, a bundle error, or
    /// the error's domain and code. A description can name the host.
    nonisolated static func describe(_ error: Error) -> String {
        let code = problemCode(of: error)
        if !code.isEmpty { return code }
        if let error = error as? SiloDirectError { return error.description }
        if error is CancellationError { return "cancelled" }
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }

    /// Runs `work` and returns when it ends or `limit` passes, whichever is
    /// first. Work that runs past the limit is cancelled and not waited for.
    nonisolated static func bounded(
        _ limit: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        _ work: @escaping @Sendable () async -> Void
    ) async {
        let finished = FirstCall()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let running = Task { await work() }
            let timer = Task {
                try? await sleep(limit)
                running.cancel()
                if finished.claim() { continuation.resume() }
            }
            Task {
                await running.value
                timer.cancel()
                if finished.claim() { continuation.resume() }
            }
        }
    }
}

/// True for the first caller of `claim()` and false for every later one.
private final class FirstCall: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}
