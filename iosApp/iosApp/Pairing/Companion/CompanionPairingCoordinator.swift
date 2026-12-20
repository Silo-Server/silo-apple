#if os(iOS)
import Foundation
import Network
import OSLog
import UIKit

/// Drives the phone side: connect to a discovered TV, let the user pick which
/// accounts on which saved servers to send (a sign-in TV gets its own server
/// and one account, no chooser), then approve each target with that
/// account's own bearer, in order: the phone's active account first, then
/// list order. A TV with TXT `acct=1` takes any accounts; one without takes
/// one per server (an older Roku one in all), and `lim` caps the count.
///
/// Comparisons (contract §C.5): the person always compares the first
/// target's code. A request whose lookup shows the session binding of a
/// compared request is approved without asking again; one with no binding
/// is compared on its own, naming its account and server; one with another
/// binding is refused. A v2 approval failure ends the exchange because
/// the receiver still awaits the current result. Report all outstanding targets.
///
/// People compare the TV's user code, the one its sign-in screen shows. The
/// match code stays on the wire as a consistency check: the code the TV
/// relayed must be the one the server reports for that request, or the
/// approval is refused. TVs released before user codes show only the match
/// words, so the setup confirm step names them on a secondary line until
/// the TV apps that show user codes have shipped. A sign-in TV always shows
/// its code (older TVs never advertised their sign-in screen).
///
/// Structure: one `run()` task consumes the inbound stream for the session's
/// whole life (mirroring the receiver), so the coordinator is never deaf — a
/// TV-side cancel or a dropped connection is surfaced immediately even while
/// the flow is paused waiting on the user's match-code decision. User actions
/// only mutate state and send; every inbound message lands in `handle`.
///
/// Every wait on the peer is bounded by a watchdog, so a stale Bonjour
/// endpoint or a wedged TV becomes an explanatory error instead of a
/// permanent spinner.
@MainActor
@Observable
final class CompanionPairingCoordinator {
    enum State: Equatable {
        case connecting
        /// Connected; offer the phone's saved servers and their accounts.
        case pickAccounts(tvName: String, sections: [CompanionServerSection])
        /// Awaiting the user's comparison of the TV's sign-in code for one
        /// target, with what approving grants: the server, and the account
        /// (nil when it couldn't be read). `matchWords` is what older TVs
        /// show instead (the server's match code), nil for a sign-in TV;
        /// remove it once the Apple TV and Android TV apps that show user
        /// codes have shipped. `step` ("2 of 4") is nil for a lone target.
        case confirmMatch(
            tvName: String,
            serverName: String,
            serverHost: String,
            accountName: String?,
            code: String,
            matchWords: String?,
            step: String? = nil
        )
        /// Pushing/approving the targets.
        case working(progress: String)
        /// The receiver has answered every push and can still take a fresh
        /// request for one of the failed logins before we finalize the inbox.
        case reviewFailures(signedIn: [String], failed: [FailedServer])
        /// `signedIn` is one line per server ("Home — alex, sam"); `failed`
        /// pairs each target that did not sign in with the reason, already
        /// phrased for the user.
        case finished(signedIn: [String], failed: [FailedServer])
        case error(String)
    }

    /// One sign-in the phone sends: a server, and which of its saved
    /// accounts approves it. `localAccountId` is nil for the account the
    /// phone uses on that server when no saved account names it.
    struct PairingTarget: Equatable, Sendable {
        let server: ServerEntry
        var localAccountId: String? = nil
        /// Sent as `pushServer.accountName` and named in results.
        var username: String? = nil
        var retryIdentity: RetryIdentity? = nil

        /// "Home — sam", or "Home" when the account has no name.
        var displayName: String {
            guard let username else { return server.displayName }
            return "\(server.displayName) — \(username)"
        }
    }

    struct RetryIdentity: Equatable, Sendable {
        let epoch: UUID
        let account: String
        let join: String?
    }

    /// One line per server, in sending order: "Home — alex, sam".
    nonisolated static func summaryLines(_ targets: [PairingTarget]) -> [String] {
        var order: [String] = []
        var names: [String: [String]] = [:]
        var servers: [String: ServerEntry] = [:]
        for target in targets {
            let id = target.server.id
            if servers[id] == nil {
                order.append(id)
                servers[id] = target.server
            }
            if let username = target.username, !(names[id] ?? []).contains(username) {
                names[id, default: []].append(username)
            }
        }
        return order.compactMap { id in
            guard let server = servers[id] else { return nil }
            let accounts = names[id] ?? []
            return accounts.isEmpty
                ? server.displayName
                : AppLanguage.string(.pairingSummarySignedIn(server.displayName, accounts.joined(separator: ", ")))
        }
    }

    struct FailedServer: Equatable, Sendable {
        let name: String
        let code: PairingFailureCode
        /// Why the phone itself couldn't approve (no usable session, a
        /// refused approval), already phrased; nil for what the TV reported.
        var message: String? = nil
        var retry: PairingTarget? = nil

        /// What to tell the phone user. The TV shows the detailed recovery
        /// (provider setup, alternate address); the phone summarises it.
        var summary: String {
            if let message { return AppLanguage.string(.pairingSummaryFailed(name, message)) }
            switch code {
            case .unreachable:
                return AppLanguage.string(.pairingSummaryUnreachable(name))
            case .identityMismatch:
                return AppLanguage.string(.pairingSummaryIdentityMismatch(name))
            case .denied:
                return AppLanguage.string(.pairingSummaryDenied(name))
            case .expired:
                return AppLanguage.string(.pairingSummaryExpired(name))
            case .updateRequired:
                return AppLanguage.string(.pairingSummaryUpdateRequired(name))
            case .saveFailed:
                return AppLanguage.string(.pairingSummarySaveFailed(name))
            case .limitReached:
                return AppLanguage.string(.pairingSummaryLimitReached(name))
            case .authFailed:
                return AppLanguage.string(.pairingSummaryAuthFailed(name))
            }
        }
    }

    enum Timeouts {
        /// Connect + TLS + the TV's `hello`. Generous enough for peer-to-peer
        /// Wi-Fi bring-up, short enough that a vanished TV isn't a trap.
        static let hello: Duration = .seconds(15)
        /// First `deviceStarted` waits on the TV user allowing the setup
        /// request on their screen — leave time to find the remote.
        static let firstDeviceStarted: Duration = .seconds(90)
        static let deviceStarted: Duration = .seconds(30)
        /// When the push offered alternate addresses, a newer TV may probe
        /// each one and then ask its user whether to use the one that
        /// answered, so `deviceStarted` can legitimately take longer. The
        /// protocol has no progress frame an older TV would tolerate, so the
        /// phone waits longer instead.
        static let firstDeviceStartedWithEndpoints: Duration = .seconds(240)
        static let deviceStartedWithEndpoints: Duration = .seconds(180)
        static let serverResult: Duration = .seconds(30)
        // Finish before the receiver's idle timeout, even if the phone
        // user leaves the summary open.
        static let review: Duration = .seconds(90)
    }

    private(set) var state: State = .connecting

    private let api: any PairingDeviceAuthorizing
    private let channel: SyncLANFound
    private let sealedPlatform: String?
    private let savedLogin: @MainActor (String, String) throws -> Account?
    private var selectedLogin: Account?
    private let store: SyncStore
    private var scopedSession: SyncTVSession?
    private(set) var missingInbox = false
    private(set) var invitationsReady = false
    var isSharedTablet: Bool { sealedPlatform == "ios" }
    var isAppleTV: Bool { sealedPlatform == "tvos" }
    private var supportsLegacy = false
    private var selectedProtocol = false
    private var canRetryAccounts = false
    private var waitingForDone = false
    private var pendingPush: UUID?
    private var receivedStart = false
    private var approvedStart = false
    private var owner: SyncLANOwner?
    private var syncAccount: SyncAccount?
    private var fingerprintsPending: SyncLANInbox?
    private var scopedSuccess = false
    private let stream: AsyncThrowingStream<PairingMessage, Error>
    /// "iPhone" or "iPad" — pairing copy names the device the user is holding.
    private let deviceModel: String
    private let availableServers: @MainActor () async -> [ServerEntry]
    private let accessToken: @MainActor (String) async -> ApproverBearer
    /// The accounts saved for a server, the one in use first.
    private let accounts: @MainActor (ServerEntry) async -> [CompanionAccountOption]
    private let activeServerId: @MainActor () -> String?
    /// A bearer for one saved account, renewed first like `accessToken`.
    private let accountAccessToken: @MainActor (_ serverId: String, _ localAccountId: String) async -> ApproverBearer
    /// The addresses a server offers besides the phone's own, or nil when the
    /// server predates the contract or the read fails. Best effort: the push
    /// then carries the phone's address alone, as before.
    private let serverEndpoints: @MainActor (ServerEntry, _ bearer: String) async -> [ServerEndpoint]?
    /// Who approving signs the TV in as, or nil when it can't be read.
    private let accountName: @MainActor (ServerEntry, _ bearer: String) async -> String?

    private var tvName: String
    /// A sign-in TV's own server: pushed alone, with no chooser.
    private let fixedServer: ServerEntry?
    /// The account a sign-in TV is signed in as, chosen on the card; nil for
    /// the one the phone uses there.
    private let fixedAccount: CompanionAccountOption?
    /// A Roku shows its user code on every screen.
    let isRoku: Bool
    /// What the TV takes from one session (TXT `acct`, `lim`).
    let chooser: CompanionAccountChooser
    private var sections: [CompanionServerSection] = []
    private var queue: [PairingTarget] = []
    private var targetCount = 0
    /// The binding of a request the person compared (contract §C.5). Later
    /// requests showing it are approved without another comparison.
    private var trustedBinding: String?
    /// What the pending comparison trusts once confirmed.
    private var pendingTrust: String?
    private var isFirstPush = true
    private var pendingUserCode: String?
    private var signedIn: [PairingTarget] = []
    private var failed: [FailedServer] = []
    private var runTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// Set once the flow reaches a deliberate end (summary, error, or a
    /// user-initiated cancel), so a trailing stream close can't repaint the
    /// terminal state and late messages are ignored.
    private var concluded = false
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "pairing.companion")

    init(
        channel: any PairingChannel,
        stream: AsyncThrowingStream<PairingMessage, Error>,
        tvName: String = "TV",
        fixedServer: ServerEntry? = nil,
        fixedAccount: CompanionAccountOption? = nil,
        isRoku: Bool = false,
        acceptsSeveralAccounts: Bool = false,
        accountLimit: Int? = nil,
        sealedPlatform: String? = nil,
        store: SyncStore? = nil,
        savedLogin: @escaping @MainActor (String, String) throws -> Account? = {
            try AccountStore.shared.account($0, onServer: $1)
        },
        api: any PairingDeviceAuthorizing = PairingDeviceAPI(),
        deviceModel: String? = nil,
        availableServers: @escaping @MainActor () async -> [ServerEntry] = { ServerRegistry.shared.sortedEntries },
        // Renewed first when it has expired or is about to: an approval is
        // sent once and never replayed after a 401.
        accessToken: @escaping @MainActor (String) async -> ApproverBearer = { await HTTPClient.shared.freshAccessToken(serverId: $0) },
        serverEndpoints: @escaping @MainActor (ServerEntry, String) async -> [ServerEndpoint]? = CompanionPairingCoordinator.offeredEndpoints,
        accountName: @escaping @MainActor (ServerEntry, String) async -> String? = { server, bearer in
            await LiveTVApprovalAPI().accountName(serverURL: server.url, bearer: bearer)
        },
        accounts: @escaping @MainActor (ServerEntry) async -> [CompanionAccountOption] = CompanionPairingCoordinator.accountOptions,
        accountAccessToken: @escaping @MainActor (String, String) async -> ApproverBearer = {
            await HTTPClient.shared.freshAccessToken(serverId: $0, localAccountId: $1)
        },
        activeServerId: @escaping @MainActor () -> String? = { ServerRegistry.shared.activeServerId }
    ) {
        self.channel = SyncLANFound(channel)
        self.sealedPlatform = sealedPlatform
        self.store = store ?? .shared
        self.savedLogin = savedLogin
        self.stream = stream
        self.tvName = tvName
        self.fixedServer = fixedServer
        self.fixedAccount = fixedAccount
        self.isRoku = isRoku
        self.chooser = CompanionAccountChooser(isRoku: isRoku, acceptsSeveralAccounts: acceptsSeveralAccounts, limit: accountLimit)
        self.activeServerId = activeServerId
        self.api = api
        self.deviceModel = deviceModel ?? UIDevice.current.model
        self.availableServers = availableServers
        self.accessToken = accessToken
        self.serverEndpoints = serverEndpoints
        self.accountName = accountName
        self.accounts = accounts
        self.accountAccessToken = accountAccessToken
    }

    /// Open the transport for a discovered TV and start its coordinator.
    /// The view never touches the session; it renders `state` and forwards
    /// user intent.
    static func connect(
        to tv: DiscoveredTV,
        server: ServerEntry? = nil,
        account: CompanionAccountOption? = nil
    ) async -> CompanionPairingCoordinator {
        let session = PairingSession(endpoint: tv.endpoint, isRoku: tv.isRoku)
        let stream = await session.open()
        let coordinator = CompanionPairingCoordinator(channel: session, stream: stream, tvName: tv.name,
            fixedServer: server, fixedAccount: account, isRoku: tv.isRoku,
            acceptsSeveralAccounts: tv.acceptsSeveralAccounts, accountLimit: tv.accountLimit)
        coordinator.start()
        return coordinator
    }

    /// Begin consuming the session. Idempotent; the stream has exactly one
    /// reader for the coordinator's whole life.
    func start() {
        guard runTask == nil else { return }
        armWatchdog(Timeouts.hello, stage: "hello", AppLanguage.string(.pairingErrorCouldntReachTv(tvName)))
        runTask = Task { await run() }
    }

    private func run() async {
        do {
            for try await message in stream {
                if let body = try channel.accept(message) { await handle(body) }
            }
            streamEnded(error: nil)
        } catch {
            streamEnded(error: error)
        }
    }

    private func streamEnded(error: Error?) {
        disarmWatchdog()
        guard !concluded else { return }
        concluded = true
        if let error {
            Self.logger.error("session error: \(String(describing: error), privacy: .public)")
        }
        state = interruptedSummary() ?? .error(AppLanguage.string(.pairingErrorConnectionLostShort(tvName)))
    }

    /// A dropped connection during the review or the inbox exchange cannot
    /// undo sign-ins that the receiver already confirmed.
    private func interruptedSummary() -> State? {
        guard queue.isEmpty, !signedIn.isEmpty else { return nil }
        missingInbox = scopedSuccess && store.enabled && !invitationsReady
        return .finished(signedIn: Self.summaryLines(signedIn), failed: failed)
    }

    // MARK: - Inbound messages

    private func handle(_ message: PairingMessage) async {
        guard !concluded else { return }
        switch message {
        case let .hello(name, tvID, receiverState, supported):
            disarmWatchdog()
            tvName = SyncDevicePeer.display(name)
            if channel.v2 {
                do {
                    if sealedPlatform != nil { try channel.resumeSender() }
                    owner = try SyncLANOwner(tvID: tvID, name: name, platform: sealedPlatform ?? (isRoku ? "roku" : "tv"))
                    supportsLegacy = supported.contains(PairingProtocol.version)
                    canRetryAccounts = receiverState == .setup
                }
                catch { await conclude(.error(AppLanguage.string(.pairingErrorConnectionLostShort(tvName))), goodbye: nil); return }
            }
            guard channel.v2 || supported.contains(PairingProtocol.version) else {
                await conclude(.error(AppLanguage.string(.pairingErrorUpdateBoth)), goodbye: .cancel(reason: "version_unsupported"))
                return
            }
            if let fixedServer {
                // A sign-in TV: push only the server it asked for.
                guard receiverState == .login else {
                    await conclude(.error(AppLanguage.string(.pairingErrorLeftSignIn(tvName))), goodbye: .cancel(reason: "state_changed"))
                    return
                }
                // One account per sign-in screen (decision D3).
                queue = [PairingTarget(server: fixedServer, localAccountId: fixedAccount?.localAccountId,
                                       username: fixedAccount?.username)]
                targetCount = 1
                await pushNext()
                return
            }
            // A nearby TV that switched from setup to sign-in must be
            // rediscovered with its advertised server identity. QR requests
            // already established their purpose in the sealed exchange.
            guard receiverState == .setup || sealedPlatform != nil else {
                await conclude(.error(AppLanguage.string(.pairingErrorSetupCancelledOn(tvName))),
                               goodbye: .cancel(reason: "state_changed"))
                return
            }
            var sections: [CompanionServerSection] = []
            for server in await availableServers() {
                let options = await accounts(server)
                if !options.isEmpty { sections.append(CompanionServerSection(server: server, accounts: options)) }
            }
            guard !concluded else { return }
            guard sections.contains(where: { $0.accounts.contains { !$0.needsSignIn } }) else {
                await conclude(.error(AppLanguage.string(.pairingErrorSignInFirstOn(deviceModel))), goodbye: .cancel(reason: "no_servers"))
                return
            }
            self.sections = sections
            state = .pickAccounts(tvName: tvName, sections: sections)
        case let .deviceStarted(url, userCode, matchCode):
            if channel.v2 {
                guard pendingPush != nil, !receivedStart, let target = queue.first,
                      ServerRegistry.normalize(url: url) == ServerRegistry.normalize(url: target.server.url)
                else { await protocolError(); return }
                receivedStart = true
            }
            disarmWatchdog()
            await handleDeviceStarted(userCode: userCode, channelCode: matchCode)
        case let .serverResult(serverURL, status, error):
            // A result names the address it was pushed with. One for another
            // server is late or stray and must not be credited to this target.
            guard pendingPush != nil, let target = queue.first,
                  ServerRegistry.normalize(url: serverURL) == ServerRegistry.normalize(url: target.server.url) else {
                if channel.v2 { await protocolError(); return }
                Self.logger.error("ignoring a result for a server other than the current target")
                return
            }
            pendingPush = nil
            disarmWatchdog()
            if channel.v2 && status == .signedIn {
                guard approvedStart else { await protocolError(); return }
                if syncAccount != nil { scopedSuccess = true }
            }
            recordResult(target, signedInOK: status == .signedIn, code: PairingFailureCode(wire: error))
            await pushNext()
        case .cancel:
            let message = AppLanguage.string(isSignIn
                ? LocalizedStringResource.pairingErrorSignInCancelledOn(tvName)
                : .pairingErrorSetupCancelledOn(tvName))
            await conclude(.error(message), goodbye: nil)
        case .done:
            guard channel.v2, waitingForDone else { await protocolError(); return }
            await conclude(.finished(signedIn: Self.summaryLines(signedIn), failed: failed), goodbye: nil)
        case let .tvFingerprints(values):
            guard let inbox = fingerprintsPending, let owner else { await protocolError(); return }
            fingerprintsPending = nil
            do {
                try await owner.save(in: store, inbox: inbox, values: values)
                invitationsReady = !values.isEmpty
                missingInbox = !invitationsReady
                try await sendDone()
            } catch { await protocolError() }
        case .pushServer, .select, .found, .tvInbox:
            if channel.v2 { await protocolError() }
        }
    }

    private func protocolError() async {
        await conclude(.error(AppLanguage.string(.pairingErrorConnectionLostShort(tvName))), goodbye: .cancel(reason: "protocol_error"))
    }

    private func handleDeviceStarted(userCode: String, channelCode: String) async {
        guard let target = queue.first else { return }
        let server = target.server
        let approver = await bearer(for: target)
        guard let token = approver.token else {
            await failCurrentAndAdvance(target, message: bearerFailureMessage(approver, server: server))
            return
        }
        do {
            let lookup: DeviceLookupResponse
            if let scopedSession {
                lookup = try await scopedSession.lookup(code: userCode)
            } else {
                lookup = try await api.lookup(serverURL: server.url, bearer: token, userCode: userCode)
            }
            guard let serverCode = lookup.matchCode, !serverCode.isEmpty else {
                // A request without its match code can't be bound to the
                // channel; a hard failure, never an unchecked approval.
                Self.logger.error("pairing server returned no match code")
                await failCurrentAndAdvance(target)
                return
            }
            // Bind every approval to the channel: the match code the TV
            // relayed must be the server's for this request, or someone is
            // splicing the session. Refuse.
            guard serverCode == channelCode else {
                Self.logger.error("pairing match code mismatch; refusing approval")
                await failCurrentAndAdvance(target)
                return
            }
            if let status = lookup.status, status != "pending" {
                await failCurrentAndAdvance(target, code: status == "denied" ? .denied : .expired)
                return
            }
            pendingUserCode = userCode
            if channel.v2 {
                guard DeviceUserCode.isComplete(userCode), lookup.status == "pending",
                      let value = channel.incoming?.binding, (try? Data(syncEncoded: value, length: 32)) != nil,
                      lookup.binding == value, lookup.temporary != true,
                      (lookup.clientPurpose ?? "device_login") == "device_login",
                      lookup.serverId == nil || lookup.serverId == server.verifiedServerId
                else { await protocolError(); return }
            }
            switch PairingApprovalDecision.decide(trusted: channel.v2 ? nil : trustedBinding, lookupBinding: lookup.binding) {
            case .approve:
                // Started by the TV holding the session secret the person
                // already vouched for; the server only mints tokens to it.
                await approveCurrent(target)
            case .refuse:
                // Another session's request spliced into this one.
                Self.logger.error("pairing session binding mismatch; refusing approval")
                await failCurrentAndAdvance(target)
            case .compare(let trust):
                // No watchdog while the user deliberates: the TV keeps its
                // device code alive, and the loop keeps reading, so a TV-side
                // cancel or drop is still surfaced immediately. People compare
                // the code the TV shows; the server's spelling of it wins.
                // A sign-in TV always shows the code: only TVs that show one
                // advertise their sign-in screen.
                pendingTrust = trust
                let shown = ServerIdentity.usable(lookup.userCode) ?? userCode
                let account: String?
                if let scopedSession { account = scopedSession.username }
                else { account = await accountName(server, token) ?? target.username }
                guard !concluded, queue.first == target else { return }
                state = .confirmMatch(
                    tvName: tvName,
                    serverName: server.displayName,
                    serverHost: TVSignInPresentation.host(of: server.url),
                    accountName: account,
                    code: shown,
                    matchWords: isSignIn || isRoku ? nil : serverCode,
                    step: stepLabel
                )
            }
        } catch {
            await failCurrentAndAdvance(target, code: UpdateRequirement(error) == nil ? .authFailed : .updateRequired)
        }
    }

    // MARK: - User actions

    /// User chose accounts to send. They go in sending order (the active
    /// account first, then list order), trimmed to what the TV takes.
    func pushSelected(_ selection: Set<CompanionAccountChoice>) async {
        guard case .pickAccounts = state else { return }
        let ordered = chooser.sendingOrder(selection, in: sections, activeServerId: activeServerId())
        guard !ordered.isEmpty else { return }
        queue = ordered.map {
            PairingTarget(server: $0.server, localAccountId: $0.account.localAccountId, username: $0.account.username)
        }
        targetCount = queue.count
        await pushNext()
    }

    /// Each retry creates a new push. No code or approval is reused. The
    /// session's successful accounts stay in place and are never requeued.
    func retry(_ failure: FailedServer) async {
        guard !concluded, case .reviewFailures = state, queue.isEmpty,
              let target = failure.retry, let index = failed.firstIndex(of: failure) else { return }
        disarmWatchdog()
        failed.remove(at: index)
        queue = [target]
        targetCount = 1
        pendingUserCode = nil
        pendingTrust = nil
        state = .working(progress: progressText(for: target))
        await pushNext()
    }

    func finishReview() async {
        guard !concluded, case .reviewFailures = state else { return }
        disarmWatchdog()
        state = .working(progress: tvName)
        await finishBatch()
    }

    /// "2 of 4" while several targets are sent, nil for one.
    private var stepLabel: String? {
        guard let position = stepPosition else { return nil }
        return AppLanguage.string(.companionStepPosition(position, targetCount))
    }

    /// The current target's place in the queue while several are sent.
    private var stepPosition: Int? {
        guard targetCount > 1 else { return nil }
        return targetCount - queue.count + 1
    }

    private func bearer(for target: PairingTarget) async -> ApproverBearer {
        guard let localAccountId = target.localAccountId else { return await accessToken(target.server.id) }
        let result = await accountAccessToken(target.server.id, localAccountId)
        if let selectedLogin {
            guard let current = try? savedLogin(localAccountId, target.server.id), current.isSignedIn,
                  current.epoch == selectedLogin.epoch, current.serverUserId == selectedLogin.serverUserId,
                  current.origin == target.server.url, current.tvOwner == nil, current.accessToken == result.token
            else { return .rejected }
        }
        return result
    }

    /// User confirmed the displayed match code matches the TV.
    func confirmMatch() async {
        guard case .confirmMatch = state, let target = queue.first else { return }
        // The person vouched for this request, so its binding (when it has
        // one and none is trusted yet) vouches for the TV's later requests.
        if trustedBinding == nil { trustedBinding = pendingTrust }
        pendingTrust = nil
        await approveCurrent(target)
    }

    /// User said the codes don't match — abort the whole session. After the
    /// first target, the accounts already signed in stay on the TV.
    func declineMatch() async {
        let isLaterTarget = targetCount - queue.count > 0
        let message = isLaterTarget
            ? AppLanguage.string(.pairingErrorCodesStopped)
            : AppLanguage.string(isSignIn ? LocalizedStringResource.pairingErrorCodesDifferSignIn : .pairingErrorCodesDifferSetup)
        await conclude(.error(message), goodbye: .cancel(reason: "match_declined"))
    }

    /// User backed out (Cancel button, or the card left the screen). The card
    /// dismisses itself, so no terminal state is shown.
    func cancel() async {
        guard !concluded else { return }
        concluded = true
        disarmWatchdog()
        await channel.closeGracefully(goodbye: .cancel(reason: "user_cancelled"))
    }

    // MARK: - Flow

    /// Signing in a TV on its sign-in screen rather than setting one up.
    var isSignIn: Bool { fixedServer != nil }

    private func sendDone() async throws {
        guard !concluded else { return }
        waitingForDone = true
        armWatchdog(Timeouts.serverResult, stage: "done", AppLanguage.string(.pairingErrorConnectionLostShort(tvName)))
        try await channel.send(.done)
    }

    // A v2 deviceStarted always needs a verified binding. Choose v1 before
    // the first frame only for ordinary discovery with no Sync memberships.
    private func needsLegacySetup() async -> Bool {
        guard supportsLegacy else { return false }
        var seen = Set<String>()
        var legacy = false
        for target in queue where seen.insert(target.server.id).inserted {
            let server = target.server
            guard !concluded, !Task.isCancelled else { return false }
            guard ServerIdentity.usable(server.verifiedServerId) != nil,
                  PairingSessionBinding.applies(to: server.url, supportsBinding: true),
                  (try? await api.capability(serverURL: server.url))?.supportsSessionBinding == true else {
                legacy = true
                break
            }
        }
        guard legacy, (try? store.load()) != nil, let vault = store.vault,
              let members = try? SyncAccount.all(vault.list.syncObjects("servers")) else { return false }
        return !queue.contains { target in
            members.contains { $0.server == target.server.verifiedServerId || $0.contains(target.server.url) }
        }
    }

    private func pushNext() async {
        guard !concluded else { return }
        if isFirstPush, channel.v2, !selectedProtocol {
            selectedProtocol = true
            state = .working(progress: AppLanguage.string(isSignIn
                ? LocalizedStringResource.companionProgressAllowSignIn(tvName, deviceModel)
                : .companionProgressAllowSetup(tvName, deviceModel)))
            do {
                if sealedPlatform != nil {
                    try store.load()
                    try await store.refreshIfAvailable()
                }
                let legacy = await needsLegacySetup()
                guard !concluded, !Task.isCancelled else { return }
                if legacy { try channel.chooseLegacy() }
                else if sealedPlatform == nil { try await channel.send(.select) }
            } catch { await protocolError(); return }
        }
        guard !concluded else { return }
        // The v2 receiver requires a deployment identity. Keep other
        // selected accounts eligible when one saved address lacks it.
        while channel.v2, let target = queue.first {
            selectedLogin = nil
            scopedSession = nil
            syncAccount = nil
            if sealedPlatform != nil, target.server.verifiedServerId == nil,
               case let .identity(identity) = await ServerIdentityResolver().probeIdentity(serverURL: target.server.url) {
                guard !concluded, queue.first == target else { return }
                var verified = target.server
                verified.verifiedServerId = identity
                queue[0] = PairingTarget(server: verified, localAccountId: target.localAccountId, username: target.username)
                continue
            }
            guard let identity = ServerIdentity.usable(target.server.verifiedServerId) else {
                recordResult(target, signedInOK: false, code: .identityMismatch)
                continue
            }
            do {
                try store.load()
                var accountID: String?
                if let localID = target.localAccountId,
                   let local = try savedLogin(localID, target.server.id) {
                    guard local.isSignedIn, local.origin == target.server.url, local.tvOwner == nil else {
                        throw SyncFailure.changed
                    }
                    selectedLogin = local
                    accountID = local.serverUserId
                    syncAccount = store.accounts.first { $0.server == identity && $0.account == accountID }
                }
                if let retry = target.retryIdentity,
                   retry.epoch != selectedLogin?.epoch || retry.account != accountID || retry.join != syncAccount?.join {
                    recordResult(target, signedInOK: false, code: .identityMismatch)
                    continue
                }
                if let syncAccount, let selectedLogin {
                    scopedSession = try await SyncTVSession(store: store, member: syncAccount, local: selectedLogin)
                }
                if sealedPlatform != nil, scopedSession == nil {
                    guard PairingSessionBinding.applies(to: target.server.url, supportsBinding: true) else {
                        recordResult(target, signedInOK: false, code: .updateRequired)
                        continue
                    }
                    guard let capability = try? await api.capability(serverURL: target.server.url) else {
                        recordResult(target, signedInOK: false, code: .unreachable)
                        continue
                    }
                    guard capability.offersDeviceSignIn, capability.supportsSessionBinding else {
                        recordResult(target, signedInOK: false, code: .updateRequired)
                        continue
                    }
                }
                if let accountID {
                    channel.scope(account: accountID, join: syncAccount?.join, storeURL: store.vault?.remote?.store)
                }
                break
            } catch SyncFailure.unsupported {
                recordResult(target, signedInOK: false, code: .updateRequired)
            } catch {
                recordResult(target, signedInOK: false, code: .authFailed)
            }
        }
        guard !concluded, !Task.isCancelled else { return }
        guard let target = queue.first else {
            if failed.contains(where: { $0.retry != nil }) {
                state = .reviewFailures(signedIn: Self.summaryLines(signedIn), failed: failed)
                watchdog = Task { [weak self] in
                    do { try await Task.sleep(for: Timeouts.review) } catch { return }
                    guard !Task.isCancelled else { return }
                    self?.watchdog = nil
                    await self?.finishReview()
                }
            } else {
                await finishBatch()
            }
            return
        }
        let server = target.server
        let firstPush = isFirstPush
        isFirstPush = false
        if firstPush {
            state = .working(progress: AppLanguage.string(isSignIn
                ? LocalizedStringResource.companionProgressAllowSignIn(tvName, deviceModel)
                : .companionProgressAllowSetup(tvName, deviceModel)))
        } else {
            state = .working(progress: progressText(for: target))
        }
        // A sign-in TV already reaches its server and ignores alternate
        // addresses, so they aren't sent to it.
        var endpoints: [ServerEndpoint]?
        if !isSignIn, let syncAccount {
            endpoints = syncAccount.routes?.filter { $0.url.hasPrefix("https://") }.map {
                ServerEndpoint(url: $0.url, kind: ServerEndpoint.Kind(rawValue: $0.kind) ?? .public)
            }
        } else if !isSignIn, server.verifiedServerId != nil,
           let token = await bearer(for: target).token {
            endpoints = await serverEndpoints(server, token)
        }
        guard !concluded, queue.first == target else { return }
        // Arm BEFORE the suspending send: the stream reader keeps running
        // while `send` is suspended, so a fast TV's `deviceStarted` could
        // otherwise land (and disarm nothing) before this task resumed and
        // armed a stale watchdog over the confirm screen.
        let offersAlternates = !(endpoints ?? []).isEmpty
        armWatchdog(
            firstPush
                ? (offersAlternates ? Timeouts.firstDeviceStartedWithEndpoints : Timeouts.firstDeviceStarted)
                : (offersAlternates ? Timeouts.deviceStartedWithEndpoints : Timeouts.deviceStarted),
            stage: "device_started",
            firstPush
                ? AppLanguage.string(.pairingErrorNoResponse(tvName))
                : AppLanguage.string(.pairingErrorStoppedRespondingShort(tvName))
        )
        do {
            receivedStart = false
            approvedStart = false
            pendingPush = UUID()
            try await channel.send(.pushServer(
                serverURL: server.url,
                serverName: server.displayName,
                serverIdentity: server.verifiedServerId,
                endpoints: endpoints,
                accountName: target.username
            ))
        } catch {
            await conclude(.error(AppLanguage.string(.pairingErrorConnectionLostShort(tvName))), goodbye: nil)
        }
    }

    private func finishBatch() async {
        if channel.v2 {
            do {
                if scopedSuccess, let owner, let inbox = try await owner.open(in: store) {
                    guard !concluded else { return }
                    fingerprintsPending = inbox
                    armWatchdog(Timeouts.serverResult, stage: "tvInbox", AppLanguage.string(.pairingErrorConnectionLostShort(tvName)))
                    try await channel.send(.tvInbox(inbox))
                } else {
                    missingInbox = scopedSuccess && store.enabled
                    try await sendDone()
                }
            } catch where SyncStore.storeUnavailable(error) && fingerprintsPending == nil && !waitingForDone {
                missingInbox = true
                do { try await sendDone() } catch { await protocolError() }
            } catch { await protocolError() }
        } else {
            await conclude(.finished(signedIn: Self.summaryLines(signedIn), failed: failed), goodbye: .done)
        }
    }

    /// "Signing in sam on Home… (2 of 4)".
    private func progressText(for target: PairingTarget) -> String {
        let base = AppLanguage.string(target.username.map { LocalizedStringResource.companionProgressSigningInAccount($0, target.server.displayName) }
            ?? .companionProgressSigningIn(target.server.displayName))
        guard let position = stepPosition else { return base }
        return AppLanguage.string(.companionProgressPosition(base, position, targetCount))
    }

    private func approveCurrent(_ target: PairingTarget) async {
        guard let push = pendingPush else { return }
        let server = target.server
        state = .working(progress: progressText(for: target))
        let approver = await bearer(for: target)
        guard !concluded, pendingPush == push, queue.first == target else { return }
        guard let token = approver.token else {
            // This target fails; the rest still go (contract §C.6). The TV
            // drops the waiting request when the next push arrives.
            await failCurrentAndAdvance(target, message: bearerFailureMessage(approver, server: server))
            return
        }
        // Armed before the suspending approve call (same reasoning as
        // `pushNext`): the TV reports back once its poll mints tokens, and
        // the window covers the HTTP round-trip plus that report.
        armWatchdog(Timeouts.serverResult, stage: "server_result", AppLanguage.string(.pairingErrorStoppedRespondingFinishing(tvName)))
        do {
            if channel.v2 {
                if let syncAccount, let owner, let binding = channel.incoming?.binding {
                    try await owner.record(in: store, account: syncAccount, binding: binding)
                    guard !concluded, pendingPush == push, queue.first == target else { return }
                }
                approvedStart = true
            }
            if let scopedSession {
                try await scopedSession.approve(code: pendingUserCode ?? "")
            } else {
                try await api.approve(serverURL: server.url, bearer: token, userCode: pendingUserCode ?? "")
            }
        } catch {
            // The approval is never re-sent, even when its answer was lost.
            guard !concluded, pendingPush == push, queue.first == target else { return }
            disarmWatchdog()
            guard Self.isDefiniteRefusal(error) else {
                // The server may have approved it after all, and the TV's
                // late result could then be credited to the next target
                // (two accounts share a server address). End the session.
                await conclude(
                    .error(stoppedMessage(approveFailureMessage(for: error, server: server))),
                    goodbye: .cancel(reason: "approve_failed")
                )
                return
            }
            // A definite refusal: this target fails and the rest still go;
            // the TV drops the request it was polling when the next push
            // (or `done`) arrives.
            await failCurrentAndAdvance(
                target,
                code: UpdateRequirement(error) == nil ? .authFailed : .updateRequired,
                message: approveFailureMessage(for: error, server: server)
            )
        }
    }

    /// Why there is no bearer to approve with. Only a session the server
    /// refused asks the person to sign in again.
    private func bearerFailureMessage(_ bearer: ApproverBearer, server: ServerEntry) -> String {
        switch bearer {
        case .providerUnavailable:
            return ExternalSignInError.reasonText("provider_unavailable")
        case .unreachable:
            return AppLanguage.string(.pairingErrorUnreachableApprove(server.displayName, deviceModel))
        case .token, .rejected:
            return AppLanguage.string(.pairingErrorSignInAgainOn(server.displayName, deviceModel))
        }
    }

    /// Whether the server definitely did not approve: it refused the
    /// session, the request, or this app or server version. A lost answer,
    /// timeout, 5xx or unreadable reply leaves the outcome unknown, and so
    /// does a 409: the request may already be approved by another phone or
    /// collected by the TV, whose result could then be credited to the next
    /// target.
    nonisolated static func isDefiniteRefusal(_ error: Error) -> Bool {
        if UpdateRequirement(error) != nil { return true }
        let refusals: Set<Int> = [401, 403, 404, 410]
        switch error {
        case APIv2Error.problem(let problem):
            return problem.identifier == "provider_unavailable" || refusals.contains(problem.status)
        case APIv2Error.httpStatus(let status):
            return refusals.contains(status)
        default:
            return false
        }
    }

    /// `message`, plus a note that earlier sign-ins are kept once any
    /// target has signed in.
    private func stoppedMessage(_ message: String) -> String {
        signedIn.isEmpty ? message : AppLanguage.string(.pairingErrorStoppedKept(message))
    }

    /// What to tell the user when the approval failed. A 409 means the
    /// request was already approved or declined, and a 410 means it expired.
    private func approveFailureMessage(for error: Error, server: ServerEntry) -> String {
        if let requirement = UpdateRequirement(error) { return requirement.message }
        switch error {
        case APIv2Error.problem(let problem) where problem.identifier == "provider_unavailable":
            return ExternalSignInError.reasonText("provider_unavailable")
        case APIv2Error.problem(let problem) where problem.status == 401:
            return AppLanguage.string(.pairingErrorSignInAgainOn(server.displayName, deviceModel))
        case APIv2Error.problem(let problem) where problem.status == 409:
            return AppLanguage.string(.pairingErrorAlreadyDecided(tvName))
        case APIv2Error.problem(let problem) where problem.status == 410 || problem.status == 404:
            return AppLanguage.string(.pairingErrorCodeExpired(tvName))
        case is URLError:
            return AppLanguage.string(.pairingErrorUnreachableApprove(server.displayName, deviceModel))
        default:
            return AppLanguage.string(.pairingErrorApproveRefused(server.displayName))
        }
    }

    private func recordResult(_ target: PairingTarget, signedInOK: Bool, code: PairingFailureCode) {
        if signedInOK {
            signedIn.append(target)
        } else {
            var failure = FailedServer(name: target.displayName, code: code)
            // Only a completed v2 setup attempt can safely accept another
            // push. Refusals, uncertain approvals and changed identities stop.
            if channel.v2, canRetryAccounts, [.unreachable, .expired, .authFailed, .saveFailed].contains(code),
               let epoch = selectedLogin?.epoch, let account = selectedLogin?.serverUserId {
                var retry = target
                retry.retryIdentity = RetryIdentity(epoch: epoch, account: account, join: syncAccount?.join)
                failure.retry = retry
            }
            failed.append(failure)
        }
        queue.removeFirst()
    }

    /// A server failed before approval (token missing, lookup failed, or the
    /// codes couldn't be bound). Only v1 can supersede the outstanding
    /// attempt by sending another `pushServer`.
    private func failCurrentAndAdvance(
        _ target: PairingTarget,
        code: PairingFailureCode = .authFailed,
        message: String? = nil
    ) async {
        pendingPush = nil
        failed.append(FailedServer(name: target.displayName, code: code, message: message))
        if !queue.isEmpty { queue.removeFirst() }
        if channel.v2 {
            failed += queue.map {
                FailedServer(name: $0.displayName, code: .authFailed, message: AppLanguage.string(.tvPairApprovalDeclinedDetail))
            }
            queue.removeAll()
            await conclude(.finished(signedIn: Self.summaryLines(signedIn), failed: failed), goodbye: .cancel(reason: "approval_failed"))
            return
        }
        await pushNext()
    }

    private func conclude(_ terminal: State, goodbye: PairingMessage?) async {
        guard !concluded else { return }
        concluded = true
        disarmWatchdog()
        if case .error = terminal, let summary = interruptedSummary() {
            state = summary
        } else {
            state = terminal
        }
        if let goodbye {
            await channel.closeGracefully(goodbye: goodbye)
        } else {
            await channel.close()
        }
    }

    // MARK: - Watchdog

    /// `stage` names the wait in the log; `message` is what the screen shows,
    /// in the app language, so it stays out of the log.
    private func armWatchdog(_ timeout: Duration, stage: StaticString, _ message: String) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.timedOut(stage: stage, message)
        }
    }

    private func disarmWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func timedOut(stage: StaticString, _ message: String) async {
        guard !concluded else { return }
        Self.logger.error("pairing wait timed out: \(String(describing: stage), privacy: .public)")
        await conclude(.error(message), goodbye: .cancel(reason: "timeout"))
    }

    // MARK: - Servers

    /// The phone's servers that currently have a stored access token.
    static func serversWithTokens() async -> [ServerEntry] {
        var result: [ServerEntry] = []
        for entry in ServerRegistry.shared.sortedEntries {
            if await accountOptions(on: entry).contains(where: { !$0.needsSignIn }) { result.append(entry) }
        }
        return result
    }

    /// The accounts saved for `server` as the chooser lists them: the one
    /// requests there use first, then most recently used, with accounts that
    /// must sign in again on this phone marked. A server with a session but
    /// no saved account record lists its account in use, unnamed.
    static func accountOptions(on server: ServerEntry) async -> [CompanionAccountOption] {
        guard let records = try? AccountStore.shared.accounts(onServer: server.id) else { return [] }
        let saved = records.filter { $0.tvOwner == nil }
            .map(SavedAccountSummary.init)
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
        let inUse = await TokenStore.shared.requestAccountId(onServer: server.id)
        let ordered = saved.filter { $0.localAccountId == inUse } + saved.filter { $0.localAccountId != inUse }
        guard !ordered.isEmpty else {
            guard records.isEmpty else { return [] }
            let token = await TokenStore.shared.getAccessToken(for: server.id)
            return (token ?? "").isEmpty ? [] : [.inUse(on: server)]
        }
        return ordered.map {
            CompanionAccountOption(serverId: server.id, localAccountId: $0.localAccountId, username: $0.username,
                                   needsSignIn: $0.needsSignIn, isInUse: $0.localAccountId == inUse)
        }
    }

    /// The other addresses `server` offers, from its connections document,
    /// read with that server's own token. Only used when the document
    /// confirms the identity the phone already verified for the server.
    static func offeredEndpoints(for server: ServerEntry, bearer: String) async -> [ServerEndpoint]? {
        guard let document = await ServerIdentityResolver().fetchConnections(
            serverURL: server.url, bearer: bearer
        ), document.serverId == server.verifiedServerId else {
            return nil
        }
        let endpoints = document.usableEndpoints
        return endpoints.isEmpty ? nil : endpoints
    }
}
#endif
