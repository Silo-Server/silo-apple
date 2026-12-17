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
    /// Reads media on the app's own stack: ``DirectConnectionsSample/take``.
    typealias Sample = @Sendable (URLRequest, _ maxBytes: Int64, _ maxMilliseconds: Int64) async
        -> DirectConnectionsSample.Result?

    let pair: Pair
    /// The newest status, for logs and for the screens that show the path.
    private(set) var status: SiloDirect.Status?
    /// The server refused the last enrollment because the account holds the
    /// most devices it may. Cleared by the next enrollment that succeeds.
    private(set) var deviceLimitReached = false
    /// The account's Connection path on this device. The engine is handed
    /// it with every capability document and at each change.
    private(set) var connectionPath: DirectConnectionPath
    /// The Connection path of the device's last enrollment in this launch:
    /// what the server plans by. Nil until one succeeds.
    private(set) var enrolledPath: DirectConnectionPath?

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
    private var observer: Task<Void, Never>?
    /// The last hand-over of the Local route's state to the engine
    /// (``setLocalRoute(_:)``).
    private var localRouteSend: Task<Void, Never>?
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
        sample: @escaping Sample = { await DirectConnectionsSample.take($0, maxBytes: $1, maxMilliseconds: $2) }
    ) {
        self.pair = pair
        self.connectionPath = connectionPath
        self.engine = engine
        self.server = server
        self.currentAuth = currentAuth
        self.sleep = sleep
        self.sample = sample
        let statuses = engine.statuses()
        observer = Task { [weak self] in
            for await status in statuses {
                guard let self, !Task.isCancelled else { return }
                self.apply(status)
            }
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
                case .replan(let replan) where replan.planID == planID:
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
            return await advised()
        }
    }

    /// The engine's advice for a request made now.
    private func advised() async -> PlaybackTransportAdvice {
        do {
            // On a Direct-only device this can wait for enrollment and a
            // path. Cancelling the caller's task ends the wait.
            let advice = try await engine.mediaTransport()
            if advice.stop { return .stop }
            if advice.mediaTransport == .direct { return .transport(.direct) }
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
        guard let bearer = await currentAuth()?.accessToken, !bearer.isEmpty else { return nil }
        let facts = Self.facts(ofPlan: plan)
        let route: SiloDirect.PlanRoute
        do {
            route = try await engine.openPlan(plan, authorization: MediaAuthorization(bearer: bearer))
        } catch let error as SiloDirectError where error.code == .planNotRunnable {
            throw await declineActions(ofUnopenedPlan: facts.planID)
        }
        let id = UUID()
        openPlans[id] = OpenPlan(route: route, media: facts.media, bearer: bearer)
        // A token that rotated while the plan opened missed this route.
        if let current = await currentAuth()?.accessToken, !current.isEmpty, current != bearer {
            await updateAuthorization(bearer: current)
        }
        guard openPlans[id] != nil else { throw DirectConnectionsClosed() }
        Self.logger.info(
            "plan opened: executor=\(route.executor.rawValue, privacy: .public) transport=\(route.mediaTransport.rawValue, privacy: .public)")
        let usesGateway = route.executor == .gateway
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

    /// The account's access token was refreshed: every gateway route sends
    /// the new one on the requests that start from now on.
    func updateAuthorization(bearer: String) async {
        var changed = false
        for (id, open) in openPlans where open.route.executor == .gateway && open.bearer != bearer {
            do {
                try await engine.updateAuthorization(open.route, MediaAuthorization(bearer: bearer))
                openPlans[id]?.bearer = bearer
                changed = true
            } catch {
                // `stale`: a newer open replaced the route, or it has ended.
            }
        }
        if changed { authorizationGeneration += 1 }
    }

    /// Gives the gateway routes the account's token as it is now, and
    /// returns ``authorizationGeneration`` after that.
    func refreshAuthorization() async -> Int {
        if let bearer = await currentAuth()?.accessToken, !bearer.isEmpty {
            await updateAuthorization(bearer: bearer)
        }
        return authorizationGeneration
    }

    // MARK: - Status

    private func apply(_ status: SiloDirect.Status) {
        guard !isClosed, !isEnding else { return }
        if Self.summary(of: status) != self.status.map(Self.summary) {
            Self.logger.info("status: \(Self.summary(of: status), privacy: .public)")
        }
        self.status = status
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
                tellPlayer(of: replan.planID, .replan, for: action.id)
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
            await fail(action, code: code)
            return
        }
        guard !isEnding else { return }
        deviceLimitReached = false
        do {
            try await engine.setTicket(
                enrollID: action.enrollID, ticket: enrollment.ticket,
                expiresAtUnixMs: Int64((enrollment.expiresAt.timeIntervalSince1970 * 1000).rounded(.down)))
            hasTicket = true
            enrolledPath = DirectConnectionPath(rawValue: action.connectionPath.rawValue)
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

    /// How long a speed test waits for the direct path after the engine's
    /// own wait ended without one.
    static let probePathWait: Duration = .seconds(3)

    /// The loopback URL of one test download of `bytes` over the direct path
    /// (contract v1, step 10). It serves one GET, on which the gateway sends
    /// the account's token and the device ID, and stops working 10 s after
    /// this call. Throws ``DirectSpeedTestUnavailable`` when no direct path
    /// is ready, which is always so while the Local route is in use.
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
            // Any refusal of the engine's is no direct path to measure.
            Self.logger.info("direct speed test unavailable: \(Self.describe(error), privacy: .public)")
            throw DirectSpeedTestUnavailable()
        }
    }

    /// One `OpenProbe`, with the account's token as it is now.
    private func openProbe(bytes: Int) async throws -> URL {
        guard !isClosed, !isEnding, let bearer = await currentAuth()?.accessToken, !bearer.isEmpty else {
            throw DirectSpeedTestUnavailable()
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

    /// The first two parts of signing out, in the contract's order: withdraw
    /// the enrollment with the login session, then close the client. The
    /// caller discards the credentials after this returns.
    ///
    /// The withdrawal is profile-scoped on the server. With no profile
    /// selected it cannot be sent, and the server withdraws the enrollment
    /// itself when the session's logout reaches it.
    func signOut() async {
        isEnding = true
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
        if mayHoldEnrollment, !isClosed, let auth = await currentAuth() {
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
        for answer in answers.values { answer.cancel() }
        answers.removeAll()
        openPlans.removeAll()
        backgroundPlans.removeAll()
        await engine.close()
        Self.logger.info("closed")
    }

    // MARK: - Helpers

    static let deviceLimitCode = "direct_device_limit"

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
