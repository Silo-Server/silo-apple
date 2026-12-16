import Foundation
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

    let pair: Pair
    /// The newest status, for logs and for the screens that show the path.
    private(set) var status: SiloDirect.Status?
    /// The server refused the last enrollment because the account holds the
    /// most devices it may. Cleared by the next enrollment that succeeds.
    private(set) var deviceLimitReached = false

    private let engine: any DirectConnectionsEngine
    private let server: any DirectConnectionsServer
    /// The login session to call the server with now: nil when the account
    /// in use is no longer this pair's, or when no profile is selected.
    private let currentAuth: @MainActor () async -> CapturedOrdinaryRequestAuth?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var observer: Task<Void, Never>?
    /// The actions already started, so a status change does not start one
    /// twice. An ID leaves when its action leaves the status.
    private var startedActions: Set<String> = []
    /// The answers in progress, by action ID.
    private var answers: [String: Task<Void, Never>] = [:]
    /// An enrollment request was sent by this client.
    private var sentEnrollment = false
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
        currentAuth: @escaping @MainActor () async -> CapturedOrdinaryRequestAuth?,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.pair = pair
        self.engine = engine
        self.server = server
        self.currentAuth = currentAuth
        self.sleep = sleep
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

    func setConnectionPath(_ path: SiloDirect.ConnectionPath) async {
        await engine.setConnectionPath(path)
    }

    func setLocalRoute(_ active: Bool) async {
        await engine.setLocalRoute(active)
    }

    func noteIntent(_ intent: SiloDirect.Intent) async {
        guard !isClosed else { return }
        await engine.noteIntent(intent)
    }

    // MARK: - Status

    private func apply(_ status: SiloDirect.Status) {
        guard !isClosed, !isEnding else { return }
        if Self.summary(of: status) != self.status.map(Self.summary) {
            Self.logger.info("status: \(Self.summary(of: status), privacy: .public)")
        }
        self.status = status
        startedActions.formIntersection(status.actions.map(\.id))
        for action in status.actions where !startedActions.contains(action.id) {
            switch action {
            case .enroll(let enroll):
                start(action.id) { await self.answer(enroll) }
            case .refreshCapability(let refresh):
                start(action.id) { await self.answer(refresh) }
            default:
                // The plan actions belong to open plans, and this client
                // opens none yet. A type a later bundle adds is skipped.
                continue
            }
        }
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
