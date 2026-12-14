import Foundation
import OSLog

/// What a nearby phone's approval of the code on a sign-in TV came to.
enum NearbySignInOutcome: Equatable, Sendable {
    case signedIn
    case failed(PairingFailureCode)
}

/// The sign-in screen's own device request, lent to the LAN receiver in
/// `login` mode. The phone approves the code the TV is already showing, so
/// there is only ever one code on screen; the sign-in screen polls, saves
/// the session and routes on, and the receiver only relays the outcome.
@MainActor
protocol NearbySignInCodeSource: AnyObject {
    /// The code on screen, waiting briefly if one is being fetched.
    func codeForNearbyApproval() async -> DeviceLoginStartResponse?
    /// Waits until that request signs in, fails, or is replaced.
    func nearbyApprovalOutcome(deviceCode: String) async -> NearbySignInOutcome
}

/// Drives the TV side of a pairing session over an accepted `PairingChannel`.
/// Persist-on-success: a pushed server URL is written to ServerRegistry /
/// TokenStore ONLY after its poll returns tokens (§5/§6 of
/// docs/superpowers/specs/2026-06-14-companion-pairing-design.md).
///
/// Two modes. `setup` (first-run screen, TXT `st=setup`) accepts any pushed
/// server and runs its own device authorization per server. `login` (the
/// sign-in screen of a TV that has a server, TXT `st=login` + `srv`) accepts
/// only a push whose verified identity is that server, and answers with the
/// code the sign-in screen already shows (`NearbySignInCodeSource`).
///
/// State drives `TVPairingReceiverView` in `TVServerSetupView` and
/// `TVLoginView`: `idle` → `linked` → `consentRequested` (the user must allow
/// the first push before any network call) → `reaching` (`unreachable` when
/// the pushed address fails; sign-in mode uses `preparingCode` instead) →
/// `awaitingApproval` → `signedIn` per server → `completed`. A failure that
/// ends the session stays on screen as `failed`; cancels and drops return to
/// `idle`.
///
/// Compiled on every platform (only tvOS uses it) so the iOS test bundle can
/// drive the state machine with a scripted channel.
@MainActor
@Observable
final class ReceiverPairingCoordinator {
    enum State: Equatable {
        case idle
        /// A phone has connected and is choosing servers on its end.
        case linked
        /// A phone asked to sign this TV in to a server; waiting for the user
        /// to allow it. The channel is unauthenticated (public PSK), so
        /// without this gate any LAN device could push a server while the TV
        /// sits on its setup screen.
        /// `accountName` is the phone's display-only claim of who it signs
        /// in, nil when it sent none.
        case consentRequested(serverName: String, accountName: String? = nil)
        /// Showing the sign-in code (`user_code`) for the named server while
        /// the phone approves; people compare it with the phone. Every push
        /// shows its own request's code, since the phone may ask to compare
        /// any of them. `matchWords` is the two-word match code, shown as a
        /// secondary line because phones released before user codes show only
        /// the words (remove it once the iOS and Android apps that compare
        /// user codes have shipped). `automatic`: this request carries the
        /// session binding and an earlier bound sign-in committed, so the
        /// phone approves it without asking the person to compare again, and
        /// the copy must not claim otherwise.
        case awaitingApproval(serverName: String, accountName: String? = nil, code: String, matchWords: String?, automatic: Bool)
        /// One pushed sign-in finished (interim, while the phone sends more
        /// servers or accounts). The count is every sign-in so far.
        case signedIn(serverCount: Int)
        /// Terminal success; every signed-in server, named for the summary.
        case completed(serverNames: [String])
        /// Checking which of the server's addresses this TV can reach, and
        /// starting device authorization there.
        case reaching(serverName: String)
        /// Sign-in mode: waiting for the sign-in screen's code to hand to the
        /// phone. No address is probed.
        case preparingCode(serverName: String)
        /// The pushed address did not answer from this TV. `help` names the
        /// network provider behind it when the server listed one; `alternate`
        /// is a verified address of the same server the user may choose
        /// instead. Nothing switches without that choice.
        case unreachable(serverName: String, help: String, alternate: ServerEndpoint?)
        /// Terminal failure for the last attempted server. Kept on screen
        /// (never clobbered back to idle by the phone's `done`/EOF) so the
        /// user sees what happened; "Try again" returns to idle. `help` is
        /// the recovery text for the failure, when there is a specific one.
        case failed(serverName: String, code: PairingFailureCode, help: String?)
    }

    /// One server pushed by the phone, with the identity and alternate
    /// addresses it offered (absent from older phones).
    struct PushedServer: Equatable, Sendable {
        let serverURL: String
        let serverName: String?
        let serverIdentity: String?
        let endpoints: [ServerEndpoint]
        /// Who the phone says it signs in (display only).
        var accountName: String? = nil

        var displayName: String { serverName ?? ServerRegistry.normalize(url: serverURL) }

        /// The provider entry behind the pushed address, when the server
        /// listed it: this is what makes the unreachable copy name the
        /// provider to set up rather than guessing from the hostname.
        var pushedProvider: ServerEndpoint? {
            let pushed = ServerRegistry.normalize(url: serverURL)
            return endpoints.first { $0.kind == .provider && $0.url == pushed }
        }

        func unreachableHelp() -> String {
            if let provider = pushedProvider {
                return provider.unreachableHelp(serverName: displayName)
            }
            return AppLanguage.string(.tvPairingUnreachablePublicAppleTv(displayName, ServerRegistry.normalize(url: serverURL)))
        }
    }

    /// What the receiver commits once a poll returns tokens.
    struct PersistedPairing: Equatable, Sendable {
        /// The address that worked from this TV. It may differ from the
        /// pushed one; the phone's saved address is never changed.
        let url: String
        let fetchedName: String?
        let verifiedServerId: String?
        let accessToken: String
        let refreshToken: String
        /// The account the tokens authenticate (`TokenPair.user.id`), bound
        /// as the session's verified account.
        let accountID: String
        var username: String? = nil
    }

    /// An account a pushed sign-in saved on this TV: new, or a saved one
    /// refreshed.
    struct CommittedAccount: Equatable, Sendable {
        let serverId: String
        let localAccountId: String
        // The same account write stores both this epoch and its TV owner.
        var epoch: UUID?
    }

    private enum AlternateChoice: Sendable {
        case useAlternate(ServerEndpoint)
        case retry
        case cancelled
    }

    /// How long a connected phone may sit completely silent (no message, no
    /// in-flight attempt) before the TV drops it and goes back to
    /// advertising. Prevents a wedged or hostile connection from holding
    /// setup mode hostage — the listener only accepts one peer at a time.
    static let idleTimeout: Duration = .seconds(180)

    enum Mode {
        case setup
        case login(serverIdentity: String, source: any NearbySignInCodeSource)

        var receiverState: PairingReceiverState { isSignIn ? .login : .setup }

        /// The sign-in screen's receiver: its copy talks about signing in,
        /// not setting up.
        var isSignIn: Bool {
            if case .login = self { return true }
            return false
        }
    }

    private(set) var state: State = .idle
    /// The distinct accounts this session saved, first signed in first. A
    /// phone may send several accounts, on one server or several, and the
    /// same account twice (a refresh, counted once). Setup mode only: in
    /// sign-in mode the sign-in screen saves the session.
    private(set) var committedAccounts: [CommittedAccount] = []
    /// Set before `run`; the advertiser publishes the matching `st`.
    var mode: Mode = .setup

    private let api: any PairingDeviceAuthorizing
    private let identityProbe: @Sendable (_ serverURL: String) async -> ServerIdentityProbeResult
    private let persist: @MainActor (PersistedPairing) async -> CommittedAccount?
    private let makeBinding: @Sendable () -> PairingSessionBinding?
    private var signedInNames: [String] = []
    /// This session's secret, made when the phone connects and sent to every
    /// HTTPS server whose capability supports binding (contract §B.1–2).
    private var sessionBinding: PairingSessionBinding?
    /// A sign-in that carried the session binding committed: the phone now
    /// trusts the binding and approves later bound requests on its own.
    private var hasBoundSignIn = false
    private var consented = false
    private var pendingPush: PushedServer?
    var acceptDiscovery: (() -> Bool)?
    var requiredServer: String?
    var renewal: TVPairingRenewal?
    private(set) var proposedStore: String?
    private var replacementEpoch: UUID?
    var replacing: Bool { replacementEpoch != nil }
    private var pairingID = ""
    private var scopedAccounts: [(CommittedAccount, SyncTVSlot.Scope)] = []
    private let registerGroup: @MainActor (String, [SyncTVSlot.Saved]) throws -> Void
    private(set) var registrationPending = false
    var inboxPending: Bool { proposedStore != nil && !receivedDone && !inboxInstalled && !scopedAccounts.isEmpty }
    var completionPending: Bool { registrationPending || inboxPending }
    private var receivedDone = false
    private var inboxInstalled = false
    private var awaitingResult = false
    /// The TV user's pending choice while `state` is `.unreachable`.
    private var alternateDecision: CheckedContinuation<AlternateChoice, Never>?
    /// The session currently being driven, so `cancel()`/consent can reach it.
    private var activeSession: (any PairingChannel)?
    /// The in-flight start+poll for the current server. Run as a separate
    /// cancellable task so the stream reader below is NEVER blocked by polling.
    private var pollTask: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    /// Prevent the stream reader from starting replacement work while an
    /// explicit TV-side teardown is waiting for the current attempt to reach
    /// its cancellation-safe boundary.
    private var isCancelling = false
    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "pairing.receiver")

    init(
        api: any PairingDeviceAuthorizing = PairingDeviceAPI(),
        makeBinding: @escaping @Sendable () -> PairingSessionBinding? = { PairingSessionBinding.random() },
        identityProbe: @escaping @Sendable (String) async -> ServerIdentityProbeResult = { url in
            await ServerIdentityResolver().probeIdentity(serverURL: url)
        },
        registerGroup: @escaping @MainActor (String, [SyncTVSlot.Saved]) throws -> Void = { id, sessions in
            #if os(tvOS) || os(iOS)
            try SyncTVInboxes.shared.registerLocalGroup(id: id, sessions: sessions)
            #endif
        },
        persist: @escaping @MainActor (PersistedPairing) async -> CommittedAccount? = ReceiverPairingCoordinator.persistServer
    ) {
        self.registerGroup = registerGroup
        self.api = api
        self.identityProbe = identityProbe
        self.persist = persist
        self.makeBinding = makeBinding
    }

    /// Consume the session stream. The stream is ALWAYS being read here; each
    /// server's start+poll runs as a cancellable separate task so a Cancel
    /// message or a dropped connection aborts the attempt immediately rather
    /// than after the poll loop finishes (§7 of the companion-pairing design
    /// spec).
    func run(session raw: any PairingChannel, stream: AsyncThrowingStream<PairingMessage, Error>, sealed: Bool = false) async {
        let session = SyncLANFound(raw, sealed: sealed)
        proposedStore = nil
        replacementEpoch = nil
        pairingID = UUID().uuidString
        scopedAccounts = []
        registrationPending = false
        receivedDone = false
        inboxInstalled = false
        awaitingResult = false
        isCancelling = false
        signedInNames = []
        committedAccounts = []
        sessionBinding = makeBinding()
        hasBoundSignIn = false
        consented = false
        pendingPush = nil
        activeSession = session
        let device = AppleDeviceIdentity.current
        do {
            try await session.send(.hello(
                tvName: device.name,
                tvDeviceId: pairingID,
                state: requiredServer == nil ? mode.receiverState : .login,
                supportedVersions: [1, 2]
            ))
            // A phone is on the line; it now picks servers on its end.
            state = .linked
            armIdleTimer(session)
            for try await wire in stream {
                guard !isCancelling, let message = try session.accept(wire) else { continue }
                armIdleTimer(session)
                switch message {
                case .select: continue
                case let .tvInbox(inbox):
                    guard session.v2, !awaitingResult, !inboxInstalled else { throw SyncFailure.malformed }
                    #if os(tvOS) || os(iOS)
                    let fields = try JSONEncoder().encode(inbox).syncObject
                    let fingerprints = try SyncTVInboxes.shared.register(
                        fields, id: pairingID, sessions: ownedSessions(), approvedStore: proposedStore)
                    inboxInstalled = true
                    registrationPending = false
                    try await session.send(.tvFingerprints(fingerprints))
                    #else
                    throw SyncFailure.unsupported
                    #endif
                case let .pushServer(serverURL, serverName, serverIdentity, endpoints, accountName):
                    guard !session.v2 || (!awaitingResult && !inboxInstalled) else { throw SyncFailure.malformed }
                    if let requiredServer, requiredServer != serverIdentity { throw SyncFailure.identity }
                    if let renewal {
                        // A renewal cannot fall back to an unbound v1 code or
                        // accept another account through a setup session.
                        guard session.v2, signedInNames.isEmpty,
                              renewal.accepts(server: serverIdentity, header: session.incoming)
                        else { throw SyncFailure.identity }
                    }
                    replacementEpoch = nil
                    if session.v2 {
                        if let store = session.incoming?.storeURL {
                            _ = try SyncTransport(store)
                            guard proposedStore == nil || proposedStore == store else { throw SyncFailure.identity }
                            if proposedStore == nil && store != SyncServices.selected.store { consented = false }
                            proposedStore = store
                        }
                        if case let .login(expected, _) = mode, expected != serverIdentity { throw SyncFailure.identity }
                        if let header = session.incoming, header.accountId != nil || header.joinId != nil {
                            guard header.accountId?.isEmpty == false, let join = header.joinId,
                                  serverIdentity != nil else { throw SyncFailure.malformed }
                            _ = try SyncTVSlot.parseTime(join)
                            #if os(tvOS) || os(iOS)
                            if let serverIdentity, let account = header.accountId {
                                replacementEpoch = try SyncTVInboxes.shared.pairedEpoch(server: serverIdentity, account: account, join: join)
                                if replacing { consented = false }
                            }
                            #endif
                        }
                        awaitingResult = true
                    }
                    // The protocol is one-server-at-a-time: a new push while
                    // one is in flight means the phone gave up on the
                    // previous server — supersede it, don't ignore the push.
                    await abandonAttempt()
                    guard !isCancelling else { return }
                    let push = PushedServer(
                        serverURL: serverURL,
                        serverName: serverName,
                        serverIdentity: ServerIdentity.usable(serverIdentity),
                        endpoints: endpoints ?? [],
                        accountName: ServerIdentity.usable(accountName)
                    )
                    if consented {
                        beginAttempt(push, session: session)
                    } else {
                        pendingPush = push
                        state = .consentRequested(serverName: push.displayName, accountName: push.accountName)
                    }
                case .done:
                    if session.v2 {
                        guard !awaitingResult else { throw SyncFailure.malformed }
                        // A completed exchange may intentionally omit an inbox.
                        // An interrupted exchange still needs the pending notice.
                        receivedDone = true
                        if registrationPending { retryRegistration() }
                        try await session.send(.done)
                    }
                    // An in-flight server has no committed result; abandon it.
                    await abandonAttempt()
                    await concludeSession(session)
                    return
                case let .cancel(reason):
                    Self.logger.notice("peer cancelled: \(reason, privacy: .private)")
                    await abandonAttempt()
                    if signedInNames.isEmpty {
                        await teardown(session: session, resetState: true)
                    } else {
                        // A peer timeout can race the persistence boundary.
                        // Never discard a sign-in that already committed.
                        state = .completed(serverNames: signedInNames)
                        await teardown(session: session, resetState: false)
                    }
                    return
                case .hello, .deviceStarted, .serverResult, .found, .tvFingerprints:
                    if session.v2 { throw SyncFailure.malformed }
                    break // TV → phone kinds; a conforming phone never sends these
                }
            }
            // Stream ended without a Done (peer closed the connection).
            guard !isCancelling else { return }
            await onStreamClosed(session)
        } catch {
            guard !isCancelling else { return }
            if error is SyncFailure { await session.closeGracefully(goodbye: .cancel(reason: "protocol_error")) }
            // Stream threw: the connection dropped mid-session.
            Self.logger.error("session error: \(String(describing: error), privacy: .public)")
            await onStreamClosed(session)
        }
    }

    private func onStreamClosed(_ session: any PairingChannel) async {
        await abandonAttempt()
        await concludeSession(session)
    }

    /// Cancels the in-flight server attempt and waits for it to unwind.
    private func abandonAttempt() async {
        pollTask?.cancel()
        await pollTask?.value
    }

    /// Land on the right terminal (or idle) state for however the session
    /// ended. Anything already signed in is a real success even if the
    /// confirmation frames were lost, so show the summary; a lone failure
    /// keeps its explanation on screen; otherwise return to idle so the
    /// advertiser can accept a fresh attempt.
    private func concludeSession(_ session: any PairingChannel) async {
        if !signedInNames.isEmpty {
            state = .completed(serverNames: signedInNames)
            await teardown(session: session, resetState: false)
        } else if case .failed = state {
            await teardown(session: session, resetState: false)
        } else {
            await teardown(session: session, resetState: true)
        }
    }

    // MARK: - Consent

    /// User allowed the pending server on the TV. Consent is per-session: the
    /// same phone may push more servers without being re-asked.
    func allowPendingServer() {
        guard case .consentRequested = state, let push = pendingPush, let session = activeSession else { return }
        guard !consented, !signedInNames.isEmpty || (acceptDiscovery?() ?? true) else { return }
        consented = true
        pendingPush = nil
        beginAttempt(push, session: session)
    }

    // MARK: - Unreachable address

    /// User chose the verified alternate address shown on the unreachable
    /// screen. Device authorization runs there; the address that works is
    /// what this TV saves.
    func useAlternateAddress() {
        guard case let .unreachable(_, _, alternate) = state, let alternate else { return }
        resumeAlternateDecision(.useAlternate(alternate))
    }

    /// User set up the network provider (or fixed the connection) and wants
    /// the pushed address tried again.
    func retryPushedAddress() {
        guard case .unreachable = state else { return }
        resumeAlternateDecision(.retry)
    }

    private func resumeAlternateDecision(_ choice: AlternateChoice) {
        guard let decision = alternateDecision else { return }
        alternateDecision = nil
        decision.resume(returning: choice)
    }

    private func awaitAlternateDecision() async -> AlternateChoice {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alternateDecision = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeAlternateDecision(.cancelled) }
        }
    }

    /// User declined the pending server — end the session; the phone is told
    /// it was cancelled on the TV.
    func denyPendingServer() async {
        guard case .consentRequested = state, let session = activeSession else { return }
        pendingPush = nil
        // Closing unwinds `run` (no successes yet), which resets to idle.
        await session.closeGracefully(goodbye: .cancel(reason: "consent_denied"))
    }

    // MARK: - Cancel / teardown

    /// Abort the active session from the UI (Cancel button, "Try again" on
    /// the failure screen, or leaving the setup screen). The phone is told
    /// this was a deliberate TV-side cancel, not a dropped connection.
    func cancel() async {
        guard !isCancelling else { return }
        isCancelling = true
        let session = activeSession
        activeSession = nil
        let task = pollTask
        pollTask = nil
        task?.cancel()
        // A cancellation can race the non-cancellable half of persistence
        // after tokens have committed. Let that task publish its signed-in
        // result before sending the cancel frame, so the phone cannot repaint
        // a successful setup as cancelled.
        await task?.value
        idleTask?.cancel()
        idleTask = nil
        if let session {
            await session.closeGracefully(goodbye: .cancel(reason: "receiver_cancelled"))
        }
        state = .idle
    }

    /// Cancel any in-flight poll, close the session, and (optionally) return
    /// the UI to idle so the advertiser can accept a fresh connection.
    private func teardown(session: any PairingChannel, resetState: Bool) async {
        pollTask?.cancel()
        pollTask = nil
        idleTask?.cancel()
        idleTask = nil
        await session.close()
        activeSession = nil
        if resetState { state = .idle }
    }

    // MARK: - Idle watchdog

    /// Re-armed on every inbound message; suspended while a poll is in
    /// flight (a poll is bounded by the server's own device-code expiry).
    private func armIdleTimer(_ session: any PairingChannel) {
        idleTask?.cancel()
        idleTask = Task {
            try? await Task.sleep(for: Self.idleTimeout)
            guard !Task.isCancelled else { return }
            Self.logger.notice("pairing session idle timeout; dropping peer")
            // Closing finishes the stream; `run` unwinds and resets state.
            await session.closeGracefully(goodbye: .cancel(reason: "idle_timeout"))
        }
    }

    // MARK: - Per-server attempt

    private func beginAttempt(_ push: PushedServer, session: any PairingChannel) {
        idleTask?.cancel()
        let mode = self.mode
        pollTask = Task { [weak self] in
            if let found = session as? SyncLANFound, found.v2 {
                await self?.handlePushServer(push, session: session)
                self?.attemptEnded(session)
                return
            }
            switch mode {
            case .setup:
                await self?.handlePushServer(push, session: session)
            case let .login(serverIdentity, source):
                await self?.handleLoginPush(push, session: session, serverIdentity: serverIdentity, source: source)
            }
            self?.attemptEnded(session)
        }
    }

    private func attemptEnded(_ session: any PairingChannel) {
        guard activeSession != nil else { return }
        armIdleTimer(session)
    }

    private func handlePushServer(_ push: PushedServer, session: any PairingChannel) async {
        // Every frame back to the phone names the PUSHED address, whatever
        // address this TV ends up using: phones key their per-server state
        // on the URL they sent.
        let pushedURL = ServerRegistry.normalize(url: push.serverURL)
        let displayName = push.displayName
        let found = session as? SyncLANFound
        let v2 = found?.v2 == true
        var api = self.api
        if v2, var live = api as? PairingDeviceAPI {
            live.pairingID = pairingID
            api = live
        }
        let device = AppleDeviceIdentity.current
        // The request this attempt opened and has not collected, so an
        // abandoned attempt can withdraw it on the server.
        var openRequest: (url: String, deviceCode: String)?
        do {
            // 0. Decide which address to sign in at. Legacy pushes (no
            //    identity) use the pushed address exactly, as before.
            if v2 {
                guard push.serverIdentity != nil else { throw AttemptFailure.phoneUpdateRequired }
                _ = try SyncTransport(pushedURL)
            }
            state = .reaching(serverName: displayName)
            let loginURL = try await resolveLoginURL(push, pushedURL: pushedURL)
            if let renewal {
                let localID = ServerRegistry.serverId(for: loginURL)
                guard let entry = ServerRegistry.shared.entry(matching: localID),
                      entry.id == renewal.serverId, entry.verifiedServerId == renewal.owner.server,
                      let saved = try AccountStore.shared.account(renewal.localAccountId, onServer: renewal.serverId),
                      saved.tvOwner == renewal.owner, saved.serverUserId == renewal.owner.account
                else { throw AttemptFailure.identityMismatch }
            }

            // 1. Start device auth against the PENDING candidate (not
            //    persisted), bound to this session when the server supports
            //    it and is reached over HTTPS. Only legacy setup can
            //    compare the code without a binding.
            let capability: APIv2DeviceCapability?
            do { capability = try await api.capability(serverURL: loginURL) }
            catch {
                try Task.checkCancellation()
                if v2 {
                    if let requirement = UpdateRequirement(error) { throw AttemptFailure.updateRequired(requirement) }
                    throw AttemptFailure.unreachable
                }
                capability = nil
            }
            try Task.checkCancellation()
            let binding = PairingSessionBinding.applies(
                to: loginURL, supportsBinding: capability?.supportsSessionBinding == true
            ) ? (v2 ? makeBinding() : sessionBinding) : nil
            if v2 {
                guard capability?.supportsSessionBinding == true else { throw AttemptFailure.updateRequired(.server) }
                guard let binding else { throw AttemptFailure.reported(.authFailed) }
                found?.bind(binding.binding)
            }
            // The phone skips the comparison only for a bound request once
            // a bound sign-in committed (it trusted the binding then). Until
            // then it asks the person to compare this code too.
            let automatic = !v2 && binding != nil && hasBoundSignIn
            let started: DeviceLoginStartResponse
            do {
                started = try await api.start(serverURL: loginURL, deviceName: device.name,
                                              devicePlatform: device.platform, binding: binding?.binding)
            } catch {
                try Task.checkCancellation()
                if let requirement = UpdateRequirement(error) { throw AttemptFailure.updateRequired(requirement) }
                throw error is URLError ? AttemptFailure.unreachable : error
            }
            openRequest = (loginURL, started.deviceCode)
            state = .awaitingApproval(serverName: displayName, accountName: push.accountName, code: started.userCode,
                                      matchWords: ServerIdentity.usable(started.matchCode), automatic: automatic)
            try await session.send(.deviceStarted(serverURL: pushedURL, userCode: started.userCode, matchCode: started.matchCode))

            // 2. Poll until approved or the device code expires. The shared
            //    policy keeps polling through a deploy, proxy hiccup or brief
            //    network loss, since none of them invalidates a live code.
            let poll: APIv2DevicePoll
            do {
                poll = try await DeviceLoginPoller.waitForApproval(
                    interval: started.interval,
                    expiresIn: started.expiresIn
                ) { [api] in
                    try await api.poll(serverURL: loginURL, deviceCode: started.deviceCode,
                                       bindingSecret: binding?.secret)
                }
            } catch let failure as DeviceLoginPoller.Failure {
                // Decided on the server: nothing is left to withdraw. An
                // expiry may be this TV's own deadline, so that request is
                // still withdrawn, as is one the server answered 404 for.
                if failure != .expired, failure != .removed { openRequest = nil }
                // An expired, already used, withdrawn or removed request all
                // read as expired.
                throw failure == .denied ? AttemptFailure.denied : AttemptFailure.expired
            } catch {
                if let requirement = UpdateRequirement(error) { throw AttemptFailure.updateRequired(requirement) }
                // An approval whose tokens cannot be collected again (the
                // server issues them once) fails as `auth_failed`; a
                // cancellation stays silent. Both are decided below.
                throw error
            }
            // Collected: nothing is left to withdraw.
            openRequest = nil
            try Task.checkCancellation() // a cancel that raced the network must win — persist nothing
            // `validated()` guarantees complete tokens on `approved`.
            guard let tokens = poll.tokens else { throw APIv2Error.incompleteAuthResponse }
            var scope: SyncTVSlot.Scope?
            if v2 {
                guard !poll.temporary else { throw SyncFailure.identity }
                let localID = ServerRegistry.serverId(for: loginURL)
                let savedID = ServerRegistry.shared.entry(matching: localID)?.id ?? localID
                guard try !AccountStore.shared.accounts(onServer: savedID).contains(where: {
                    $0.isSignedIn && $0.serverUserId == tokens.user.id && $0.epoch != replacementEpoch
                }) else { throw SyncFailure.changed }
                if let account = found?.incoming?.accountId, let join = found?.incoming?.joinId,
                   let server = push.serverIdentity {
                    guard account == tokens.user.id else { throw AttemptFailure.identityMismatch }
                    scope = try SyncTVSlot.Scope(["serverId": server, "accountId": account, "joinId": join])
                }
            }
            // Nothing is committed when this returns false. The catch
            // stays silent when the attempt was cancelled (whoever
            // cancelled owns state) and otherwise shows the failure
            // and tells the phone, so neither device waits it out.
            let association = scope.map { TVAccountOwnership(pairing: pairingID, server: $0.server, account: $0.account, join: $0.join) }
            let credentials = PersistedPairing(
                url: loginURL,
                fetchedName: push.serverName,
                verifiedServerId: push.serverIdentity,
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                accountID: tokens.user.id,
                username: tokens.user.username
            )
            let approval = v2 ? TVPairingWriteExpectation(replacementEpoch: replacementEpoch) : nil
            let installed = await TVPairingWriteExpectation.$approved.withValue(approval) {
                await TVPairingRenewal.$replacing.withValue(renewal) {
                    await TVAccountOwnership.$installing.withValue(association) { await persist(credentials) }
                }
            }
            guard let committed = installed else {
                // A cancellation before the first write is not a failure
                // (the catch below returns quietly).
                try Task.checkCancellation()
                throw AttemptFailure.saveFailed
            }
            // Persistence is the commit point. All remaining work is
            // nonthrowing: secondary index failures cannot change the result.
            if let index = committedAccounts.firstIndex(where: { $0.localAccountId == committed.localAccountId }) {
                committedAccounts[index] = committed
            } else {
                committedAccounts.append(committed)
            }
            if let scope {
                scopedAccounts.removeAll { $0.0.localAccountId == committed.localAccountId }
                scopedAccounts.append((committed, scope))
                retryRegistration()
            }
            if binding != nil { hasBoundSignIn = true }
            signedInNames.append(displayName)
            state = .signedIn(serverCount: signedInNames.count)
            // Best-effort: the tokens are committed, so a lost
            // confirmation frame must not repaint a real sign-in as a
            // failure. If the send is lost the phone may undercount,
            // but EOF-after-success still completes on both ends.
            awaitingResult = false
            await session.queue(.serverResult(serverURL: pushedURL, status: .signedIn, error: nil))
        } catch {
            if let openRequest { withdraw(openRequest.deviceCode, at: openRequest.url, api: api) }
            // Persist-on-success: nothing was written, so nothing to roll back.
            if Task.isCancelled {
                // Peer cancelled, superseded this server, or the connection
                // dropped. The attempt is void; whoever cancelled owns state.
                Self.logger.notice("server pairing attempt cancelled")
                return
            }
            Self.logger.error("server pairing failed: \(String(describing: error), privacy: .private)")
            let failure = error as? AttemptFailure
            let code = failure?.code ?? .authFailed
            state = .failed(serverName: displayName, code: code, help: failure?.help(for: push))
            awaitingResult = false
            try? await session.send(.serverResult(serverURL: pushedURL, status: .failed, error: code.wireValue))
        }
    }

    private func ownedSessions() throws -> [SyncTVSlot.Saved] {
        try scopedAccounts.map { committed, scope in
            let epoch: UUID
            if let installed = committed.epoch {
                epoch = installed
            } else {
                // A recovery read may only adopt the credential this
                // pairing owns. A later manual sign-in is independent.
                let owner = TVAccountOwnership(pairing: pairingID, server: scope.server, account: scope.account, join: scope.join)
                guard let row = try AccountStore.shared.account(committed.localAccountId, onServer: committed.serverId),
                      row.isSignedIn, row.tvOwner == owner, row.serverUserId == scope.account,
                      let current = row.epoch else { throw SyncFailure.storage }
                epoch = current
            }
            return SyncTVSlot.Saved(scope: scope, server: committed.serverId, account: committed.localAccountId, epoch: epoch)
        }
    }

    /// Retry only the local index. The credentials and ownership survive
    /// independently, so foreground reconciliation can also recover them.
    func retryRegistration() {
        guard !inboxInstalled, !scopedAccounts.isEmpty else { return }
        do {
            try registerGroup(pairingID, ownedSessions())
            registrationPending = false
        } catch {
            registrationPending = true
            Self.logger.error("paired account saved, local group registration pending")
        }
    }

    private enum AttemptFailure: Error {
        case unreachable
        case identityMismatch
        /// A sign-in TV got a push without a server identity: the phone
        /// predates sign-in TVs and can't say which server it means.
        case phoneUpdateRequired
        case denied
        case expired
        /// The server is v1-only, or no longer accepts this app version.
        case updateRequired(UpdateRequirement)
        /// Approved, but this TV could not save the session.
        case saveFailed
        /// The sign-in screen reported a failure for its own request.
        case reported(PairingFailureCode)

        var code: PairingFailureCode {
            switch self {
            case .unreachable: return .unreachable
            case .identityMismatch: return .identityMismatch
            case .phoneUpdateRequired: return .updateRequired
            case .denied: return .denied
            case .expired: return .expired
            case .updateRequired: return .updateRequired
            case .saveFailed: return .saveFailed
            case .reported(let code): return code
            }
        }

        func help(for push: PushedServer) -> String? {
            switch self {
            case .unreachable: return push.unreachableHelp()
            case .updateRequired(let requirement): return requirement.message
            case .phoneUpdateRequired: return AppLanguage.string(.tvPairingFailedPhoneUpdateAppleTv)
            case .identityMismatch, .denied, .expired, .saveFailed, .reported: return nil
            }
        }
    }

    /// Withdraw a request this attempt opened and abandoned, so its code
    /// can't be approved after the TV stopped waiting. Follows the shared
    /// withdraw policy: only when the server's capability offers cancel.
    /// Best effort; the answer changes nothing here.
    private func withdraw(_ deviceCode: String, at serverURL: String, api: any PairingDeviceAuthorizing) {
        Task {
            let capability = try? await api.capability(serverURL: serverURL)
            await api.withdraw(serverURL: serverURL, deviceCode: deviceCode, capability: capability)
        }
    }

    // MARK: - Sign-in mode

    /// `login` mode: the phone pushed a server for a TV that is signed out of
    /// one server. Only that server (by verified identity) is accepted, and
    /// the phone approves the code the sign-in screen already shows; that
    /// screen collects and saves the session.
    private func handleLoginPush(
        _ push: PushedServer,
        session: any PairingChannel,
        serverIdentity: String,
        source: any NearbySignInCodeSource
    ) async {
        let pushedURL = ServerRegistry.normalize(url: push.serverURL)
        let displayName = push.displayName
        do {
            guard let pushedIdentity = push.serverIdentity else { throw AttemptFailure.phoneUpdateRequired }
            guard pushedIdentity == serverIdentity else { throw AttemptFailure.identityMismatch }
            state = .preparingCode(serverName: displayName)
            guard let code = await source.codeForNearbyApproval() else { throw AttemptFailure.expired }
            try Task.checkCancellation()
            state = .awaitingApproval(serverName: displayName, accountName: push.accountName, code: code.userCode,
                                      matchWords: ServerIdentity.usable(code.matchCode), automatic: false)
            try await session.send(.deviceStarted(serverURL: pushedURL, userCode: code.userCode, matchCode: code.matchCode))
            let outcome = await source.nearbyApprovalOutcome(deviceCode: code.deviceCode)
            try Task.checkCancellation()
            switch outcome {
            case .signedIn:
                signedInNames.append(displayName)
                state = .signedIn(serverCount: signedInNames.count)
                await session.queue(.serverResult(serverURL: pushedURL, status: .signedIn, error: nil))
            case .failed(let code):
                throw AttemptFailure.reported(code)
            }
        } catch {
            if Task.isCancelled {
                Self.logger.notice("sign-in pairing attempt cancelled")
                return
            }
            let failure = error as? AttemptFailure
            let code = failure?.code ?? .authFailed
            state = .failed(serverName: displayName, code: code, help: failure?.help(for: push))
            try? await session.send(.serverResult(serverURL: pushedURL, status: .failed, error: code.wireValue))
        }
    }

    /// The address to run device authorization at.
    ///
    /// With an identity, the pushed address must answer with that identity
    /// from this TV. If it does not answer at all, the server's other
    /// addresses are checked for the same identity and the first match is
    /// OFFERED, never taken: the user sees why the pushed address failed
    /// (usually a network provider to set up on the TV) and chooses between
    /// the alternate and a retry. An address answering with a different
    /// identity is never used, whether pushed or alternate.
    private func resolveLoginURL(_ push: PushedServer, pushedURL: String) async throws -> String {
        guard let expected = push.serverIdentity else { return pushedURL }
        while true {
            try Task.checkCancellation()
            switch await identityProbe(pushedURL) {
            case .identity(let id) where id == expected:
                return pushedURL
            case .identity, .unsupportedServer:
                // The phone verified this identity at this very address; a
                // different answer from here is not the server it meant.
                throw AttemptFailure.identityMismatch
            case .unreachable:
                break
            }

            let alternate = await firstReachableAlternate(push, pushedURL: pushedURL, expected: expected)
            try Task.checkCancellation()
            state = .unreachable(serverName: push.displayName, help: push.unreachableHelp(), alternate: alternate)
            switch await awaitAlternateDecision() {
            case .useAlternate(let endpoint):
                state = .reaching(serverName: push.displayName)
                return endpoint.url
            case .retry:
                state = .reaching(serverName: push.displayName)
                continue
            case .cancelled:
                throw CancellationError()
            }
        }
    }

    private func firstReachableAlternate(
        _ push: PushedServer,
        pushedURL: String,
        expected: String
    ) async -> ServerEndpoint? {
        for endpoint in push.endpoints where endpoint.url != pushedURL {
            if Task.isCancelled { return nil }
            if case .identity(let id) = await identityProbe(endpoint.url), id == expected {
                return endpoint
            }
        }
        return nil
    }

    /// Commit the now-trusted server + tokens. Runs only after a successful
    /// poll. Returns the account saved, or nil when nothing was committed.
    static func persistServer(_ pairing: PersistedPairing) async -> CommittedAccount? {
        let access = pairing.accessToken
        let refresh = pairing.refreshToken
        guard let transitionLease = await HTTPClient.shared.beginIdentityTransition() else {
            return nil
        }
        guard !Task.isCancelled else {
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            return nil
        }
        await HTTPClient.shared.cancelInFlightRequests()
        guard !Task.isCancelled else {
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            return nil
        }
        let previousTokenServerID = await TokenStore.shared.getActiveServerId()
        let previousServerURL = await TokenStore.shared.getServerUrl()
        let previousProfileID = await TokenStore.shared.getProfileId()
        let previousProfileToken = await TokenStore.shared.getProfileToken()
        // A server already saved under a differently cased URL keeps that
        // entry's id and URL, which key its credentials and settings. Look
        // it up inside the transition so a pairing that saved it first is seen.
        let pairedID = ServerRegistry.serverId(for: pairing.url)
        let saved = ServerRegistry.shared.entry(matching: pairedID)
        let url = saved?.url ?? pairing.url
        let id = saved?.id ?? pairedID
        // Device authorization adds an account to an already-saved server
        // URL, or refreshes it when it is already saved. Preserve the
        // server's name; the account install below never carries the
        // previous account's profile selection across that credential
        // boundary.
        let entry = ServerEntry(
            id: id,
            url: url,
            fetchedName: pairing.fetchedName,
            lastUsedAt: Date(),
            verifiedServerId: pairing.verifiedServerId
        )
        // Re-pairing an already saved server changes its accounts in the
        // install below, before the registry commit can still fail. Keep
        // what the server's accounts and their profile proofs held, so
        // either failure puts them back instead of leaving the new
        // credentials behind a reported failure.
        let previousSession = await TokenStore.shared.accountSessionSnapshot(for: id)
        guard previousSession != .unreadable else {
            // A slot that cannot be read cannot be restored either; refuse
            // before anything is mutated rather than fail half way.
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            return nil
        }
        // From this first persistent mutation onward the transaction must
        // finish even if the pairing task is cancelled. Publishing failure
        // after committed credentials would make the phone and TV disagree.
        guard ServerRegistry.shared.addOrUpdate(entry) != nil else {
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            return nil
        }
        await TokenStore.shared.setServerUrl(url)
        await TokenStore.shared.switchActiveServer(serverId: id)
        // Only clear the profile once the account write succeeds. A stale
        // pairing must leave a newer login and its profile proof intact.
        // One rollback for both failure points below. The slot is restored
        // first (a failed install has still blocked the runtime session
        // and may have adopted the slot; a failed commit has the candidate's
        // tokens persisted in it), then the URL and profile, so the previous
        // server reads exactly as it did before pairing started. When the
        // slot itself cannot be restored the token store keeps that server
        // blocked (fail closed) and pairing still reports failure; the
        // registry entry stays either way so the user can retry.
        func rollBack() async {
            let restored = await TokenStore.shared.restoreAccountSession(previousSession, for: id)
            if !restored {
                Self.logger.error("pairing rollback could not restore the previous session; the server stays blocked until relaunch")
            }
            await TokenStore.shared.setServerUrl(previousServerURL)
            await TokenStore.shared.switchActiveServer(serverId: previousTokenServerID)
            await TokenStore.shared.setProfileId(previousProfileID)
            _ = await TokenStore.shared.setProfileToken(previousProfileToken)
            await HTTPClient.shared.endIdentityTransition(transitionLease)
        }
        let installed: AccountSignInResult
        do {
            // Added beside the server's other accounts, as every sign-in
            // is: a phone may send several accounts for one server.
            installed = try await TokenStore.shared.installAccountSession(
                accessToken: access,
                refreshToken: refresh,
                accountID: pairing.accountID,
                username: pairing.username,
                clearProfile: true,
                replacingOtherAccounts: AuthService.signInReplacesOtherAccounts
            )
        } catch AccountStoreError.credentialsChanged {
            // This refusal precedes the write. Restoring the old snapshot
            // could undo the newer login that caused the refusal.
            await TokenStore.shared.setServerUrl(previousServerURL)
            await TokenStore.shared.switchActiveServer(serverId: previousTokenServerID)
            await HTTPClient.shared.endIdentityTransition(transitionLease)
            return nil
        } catch {
            Self.logger.error("pairing session install failed: \(String(describing: error), privacy: .private)")
            await rollBack()
            return nil
        }
        guard await ServerRegistry.shared.commitSwitchTo(
            serverId: id,
            holding: transitionLease
        ) else {
            await rollBack()
            return nil
        }
        // A new account starts on Who's Watching, and any account it
        // replaced leaves nothing remembered behind. A saved account that
        // signed in again keeps its remembered profile (contract §B.7).
        ProfileLaunchPreferences.shared.clearRememberedProfile(
            forAccounts: (installed.refreshedExisting ? [] : [installed.account.localAccountId]) + installed.removedAccountIds
        )
        await HTTPClient.shared.endIdentityTransition(transitionLease)
        await ServerRegistry.shared.refreshFeaturesAfterGatedServerSwitch()
        return CommittedAccount(serverId: id, localAccountId: installed.account.localAccountId, epoch: installed.account.epoch)
    }
}

/// Where the TV goes once a phone's session ends (contract §B.7): one
/// account signed in opens its "Who's watching?"; several make the first one
/// the open account and show Change Account on its server, focused on its
/// card, so Back opens its picker.
enum PairingSessionEnd: Equatable, Sendable {
    case nothingSignedIn
    case openPicker(ReceiverPairingCoordinator.CommittedAccount)
    case changeAccount(first: ReceiverPairingCoordinator.CommittedAccount)

    init(committed: [ReceiverPairingCoordinator.CommittedAccount]) {
        var seen = Set<String>()
        let distinct = committed.filter { seen.insert($0.localAccountId).inserted }
        guard let first = distinct.first else {
            self = .nothingSignedIn
            return
        }
        self = distinct.count == 1 ? .openPicker(first) : .changeAccount(first: first)
    }
}

extension TVPairingRenewal {
    func accepts(server: String?, header: SyncLANHeader?) -> Bool {
        guard let header, header.v == 2 else { return false }
        return owner.server == server && owner.account == header.accountId && owner.join == header.joinId
    }
}
