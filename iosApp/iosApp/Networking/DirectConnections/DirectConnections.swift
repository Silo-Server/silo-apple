#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Observation
import OSLog
import SiloDirect

/// Direct connections for the account in use: media carried over a direct
/// UDP path to the API host by the Silo Direct bundle (silo-apple#1248).
///
/// It keeps one ``DirectConnectionsCoordinator`` for the signed-in account on
/// the active server, makes it on the first capability document the server
/// serves that account, and closes it when the account signs out or another
/// takes its place. The rest of the app calls this type and never the bundle.
///
/// A client is named by the server's `server_id` and the account's ID on the
/// server, so none is made until the app knows both. A migrated session
/// learns its account ID from its first verified account read, and a saved
/// server its `server_id` from the identity read; a refresh asks for whichever
/// is missing once, and until then an Automatic account plays on the regular
/// path.
///
/// The account's Connection path is kept apart from its client. An account
/// set to Direct only is held to that whether or not it has a client: the
/// choice the viewer made decides, not what the server last served.
@MainActor
@Observable
final class DirectConnections {
    static let shared = DirectConnections()

    /// What the account in use allows now.
    enum Resolution: Equatable, Sendable {
        /// No account's login session is in use: there is no client.
        case signedOut
        /// A temporary playback identity is in use (tvOS remote playback).
        /// Direct is not used under it, and the signed-in account's client
        /// is left as it is.
        case temporary
        /// An account is signed in, and the pair cannot be named yet.
        case unidentified(registryServerID: String, localAccountID: String, missing: MissingIdentity)
        /// `auth` is nil while no profile is selected: the server operations
        /// are profile-scoped, so nothing is fetched until one is.
        case identified(DirectConnectionsCoordinator.Pair, auth: CapturedOrdinaryRequestAuth?)
    }

    enum MissingIdentity: Equatable, Sendable {
        /// The saved server has no verified `server_id` yet.
        case serverID
        /// The session has no verified account ID yet.
        case accountID
        /// The saved address is not a URL the bundle can take.
        case address
    }

    struct Environment {
        var resolve: @MainActor () async -> Resolution
        /// Asks the app to learn what is missing. Called at most once in a
        /// refresh, which then resolves again.
        var learn: @MainActor (MissingIdentity) async -> Void
        var server: any DirectConnectionsServer
        var makeEngine: @Sendable (_ baseURL: URL, _ deviceID: String, _ storageKey: String) async throws
            -> any DirectConnectionsEngine
        var deviceID: @MainActor () -> String
        /// The saved account in use, read without a wait. Nil while none is
        /// selected on the active server.
        var accountInUse: @MainActor () -> AccountSelection?
        /// A saved account's Connection path on this device, and where a new
        /// choice is kept.
        var connectionPath: @MainActor (AccountSelection) -> DirectConnectionPath
        var saveConnectionPath: @MainActor (DirectConnectionPath, AccountSelection) -> Void
        /// What a speed test measured on both paths over a network, by
        /// ``BandwidthProbeNetwork/key``, and where a new one is kept.
        var routeComparison: @MainActor (AccountSelection, _ network: String) -> DirectRouteComparison? = { _, _ in nil }
        var saveRouteComparison: @MainActor (DirectRouteComparison, AccountSelection, _ network: String) -> Void
            = { _, _, _ in }
        /// Whether playback on the direct path kept stalling on a network
        /// (``DirectStallStore``), and where that is noted or forgotten.
        var directStalled: @MainActor (AccountSelection, _ network: String) -> Bool = { _, _ in false }
        var saveDirectStalled: @MainActor (Bool, AccountSelection, _ network: String) -> Void = { _, _, _ in }
        /// The network in use, by the same key.
        var network: @MainActor () -> String = { "" }
        /// Whether the Local route to the server `ServerEntry.id` names is in
        /// use now.
        var localRouteActive: @MainActor (_ registryServerID: String) -> Bool
        var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        /// How long a request waits for its account's client
        /// (``DirectConnections/clientWait``).
        var clientWait: Duration = DirectConnections.clientWait
        /// How long the engine gets to find a path before an Automatic
        /// start takes the regular one
        /// (``DirectConnectionsCoordinator/startPathWait``).
        var startPathWait: Duration = DirectConnectionsCoordinator.startPathWait
        /// How often the hold that keeps a client's engine up while the app
        /// is in use is renewed (``DirectEngineLifetime``). Nil keeps none
        /// up.
        var engineRenewal: Duration? = DirectEngineLifetime.renewal
        /// Whether the app is in use now, for holding the engine up.
        var appIsActive: @MainActor () -> Bool = { true }
        /// Whether the app is in the background, where the bundle runs no
        /// engine for a start to wait on.
        var appIsInBackground: @MainActor () -> Bool = { false }
    }

    /// An account whose sign-out is under way, as the rest of the app names
    /// it. A nil account is every account on the server.
    private struct SignOut: Equatable {
        let registryServerID: String
        let localAccountID: String?

        func covers(_ pair: DirectConnectionsCoordinator.Pair) -> Bool {
            pair.registryServerID == registryServerID && (localAccountID == nil || pair.localAccountID == localAccountID)
        }
    }

    private let environment: Environment
    private(set) var coordinator: DirectConnectionsCoordinator?
    /// The last refresh or input queued. Each waits for the one before it,
    /// so no two interleave.
    private var tail: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    /// The reads made again for the host since the last read the app asked for.
    private var hostRetries = 0
    /// The sign-outs between ``signOut`` and ``signOutEnded``. No client is
    /// made for an account one of them covers: its enrollment was withdrawn
    /// and its credentials are about to go.
    private var signOuts: [SignOut] = []
    #if DEBUG
    /// Observe an accepted teardown in the calling task without replacing the shared client.
    @TaskLocal static var signOutBeganForTesting: (@Sendable (String) -> Void)?
    #endif
    /// A detached client can still be withdrawing. An overlapping removal
    /// must join its task before discarding the credentials it uses.
    private var withdrawals: [(pair: DirectConnectionsCoordinator.Pair, task: Task<Void, Never>)] = []

    /// Rises when the Connection path the player asks for may have changed: a
    /// new choice was kept, or another account came into use. Nothing
    /// observes the store that holds it.
    private var pathRevision = 0
    /// The account in use at the last capability read.
    private var lastAccountInUse: AccountSelection?
    /// The account whose capability read last ended, with or without a
    /// client: a start of its own has no read left to wait for.
    private var lastAccountRead: AccountSelection?
    /// The profile the client's last capability document was read for.
    private var lastProfileRead: String?
    /// The requests that wait for a client (``waitForClient(serving:)``).
    /// One capability read serves them all.
    private var clientWaiters: [AsyncStream<Void>.Continuation] = []

    static let retryReason = "capability_retry"
    static let clientWaitReason = "request_waits"
    /// How long a request waits for its account's client when there is
    /// none: one capability read and the making of the client. The client
    /// then waits for a path by its own budget.
    nonisolated static let clientWait: Duration = .seconds(5)
    /// The server's `Retry-After` for a store or settings read that is not
    /// ready (`docs/direct-connections-api.md`, "Problem Codes").
    static let unavailableRetryDelay: Duration = .seconds(5)
    static let hostRetryReason = "host_not_ready"
    /// A server that restarted offers Direct, but its host takes no
    /// connections until the engine lease is free, about 100 seconds. A read
    /// made meanwhile is made again this often, at most this many times.
    static let hostRetryDelay: Duration = .seconds(30)
    static let hostRetryLimit = 4

    private nonisolated static let logger = Logger(subsystem: "org.siloserver.silo", category: "direct.connections")

    init(environment: Environment = .live) {
        self.environment = environment
    }

    // MARK: - Capability

    /// Fetches the capability document and hands it to the client of the
    /// account in use, with the device's connection path and Local route.
    /// Called after a profile is selected (which every sign-in leads to),
    /// foregrounding, a reconnect and a change of the account's access: the
    /// moments the server contract names (Silo rule 1), and a few more.
    func refresh(reason: String) async {
        await enqueue { await self.performRefresh(reason: reason) }
    }

    private func performRefresh(reason: String) async {
        if reason != Self.retryReason, reason != Self.hostRetryReason { hostRetries = 0 }
        // A sign-in or a switch ends in a read. The screens that show the
        // account's Connection path are drawn again for the new account.
        let account = environment.accountInUse()
        if account != lastAccountInUse {
            lastAccountInUse = account
            pathRevision += 1
        }
        var resolution = await environment.resolve()
        if case .unidentified(_, _, let missing) = resolution {
            await environment.learn(missing)
            resolution = await environment.resolve()
        }
        switch resolution {
        case .signedOut:
            await closeCoordinator()
            // The account that signs in next, the same one included, has
            // its first read to make.
            lastAccountRead = nil
        case .temporary:
            return
        case .unidentified(let registryServerID, let localAccountID, let missing):
            if let pair = coordinator?.pair,
               pair.registryServerID != registryServerID || pair.localAccountID != localAccountID {
                await closeCoordinator()
            }
            lastAccountRead = account
            Self.logger.info("no client: \(String(describing: missing), privacy: .public) unknown")
        case .identified(let pair, let auth):
            if let current = coordinator, current.pair != pair { await closeCoordinator() }
            // With no profile selected nothing is read: the read that
            // follows the selection is the account's first.
            guard let auth, !isSigningOut(pair) else { return }
            defer { lastAccountRead = account }
            let document: Data
            do {
                document = try await environment.server.capabilityDocument(auth: auth)
            } catch {
                Self.logger.notice(
                    "capability not fetched (\(reason, privacy: .public)): \(DirectConnectionsCoordinator.describe(error), privacy: .public)")
                retryIfUnavailable(error, reason: reason)
                return
            }
            Self.logger.info("capability read (\(reason, privacy: .public))")
            // The account in use can change, or begin to sign out, while the
            // request runs.
            guard case .identified(pair, _) = await environment.resolve(),
                  let coordinator = await coordinator(for: pair) else { return }
            if auth.profileId != lastProfileRead {
                lastProfileRead = auth.profileId
                coordinator.profileChanged()
            }
            await coordinator.setConnectionPath(environment.connectionPath(pair.account))
            await coordinator.setLocalRoute(environment.localRouteActive(pair.registryServerID))
            await coordinator.setCapability(document)
            // A read is made when the app opens or returns: the engine comes
            // up with it.
            await coordinator.bringEngineUp()
            if hostRetries < Self.hostRetryLimit, Self.hostIsNotReady(document) {
                hostRetries += 1
                scheduleRetry(after: Self.hostRetryDelay, reason: Self.hostRetryReason)
            }
        }
    }

    /// A server that has not read its Direct settings yet answers `503` and
    /// asks for another try in a few seconds. One more read is made then;
    /// after that the next refresh the app makes reads again.
    private func retryIfUnavailable(_ error: Error, reason: String) {
        guard reason != Self.retryReason, Self.isUnavailable(error) else { return }
        scheduleRetry(after: Self.unavailableRetryDelay, reason: Self.retryReason)
    }

    private func scheduleRetry(after delay: Duration, reason: String) {
        retry?.cancel()
        let sleep = environment.sleep
        retry = Task {
            guard (try? await sleep(delay)) != nil, !Task.isCancelled else { return }
            await self.refresh(reason: reason)
        }
    }

    /// Whether the document offers Direct to this account while the API host
    /// takes no connections yet. The bundle reads such a document as no host,
    /// and nothing announces that the host became ready.
    private static func hostIsNotReady(_ document: Data) -> Bool {
        struct Capability: Decodable {
            struct Host: Decodable {
                let hostId: String
                let state: String
            }
            let state: String
            let allowed: Bool
            let hosts: [Host]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let capability = try? decoder.decode(Capability.self, from: document),
              capability.state == "available", capability.allowed,
              let host = capability.hosts.first(where: { $0.hostId == "api" }) else { return false }
        return host.state != "available"
    }

    private static func isUnavailable(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.problem(let problem): return problem.status == 503
        case APIv2Error.httpStatus(503): return true
        default: return false
        }
    }

    /// The pair's coordinator, made now when there is none. Nil when the
    /// account began to sign out meanwhile, or when the bundle refuses the
    /// client: the address or key is malformed, or the node key store cannot
    /// be read.
    private func coordinator(for pair: DirectConnectionsCoordinator.Pair) async -> DirectConnectionsCoordinator? {
        guard !isSigningOut(pair) else { return nil }
        if let coordinator, coordinator.pair == pair { return coordinator }
        let engine: any DirectConnectionsEngine
        do {
            engine = try await environment.makeEngine(pair.baseURL, environment.deviceID(), pair.storageKey)
        } catch {
            Self.logger.error("client not created: \(DirectConnectionsCoordinator.describe(error), privacy: .public)")
            return nil
        }
        guard !isSigningOut(pair) else {
            await engine.close()
            return nil
        }
        let resolve = environment.resolve
        let made = DirectConnectionsCoordinator(
            pair: pair, engine: engine, server: environment.server,
            connectionPath: environment.connectionPath(pair.account),
            currentAuth: {
                guard case .identified(pair, let auth) = await resolve() else { return nil }
                return auth
            },
            sleep: environment.sleep,
            startPathWait: environment.startPathWait,
            engineRenewal: environment.engineRenewal,
            appIsActive: environment.appIsActive,
            appIsInBackground: environment.appIsInBackground,
            prefersRegularPath: { [weak self] in self?.prefersRegularPath(for: pair.account) ?? false })
        coordinator = made
        Self.logger.info("client created")
        return made
    }

    // MARK: - Inputs

    /// The Local route to the active server came into use or went out of it.
    func localRouteChanged() {
        Task {
            await enqueue {
                guard let coordinator = self.coordinator else { return }
                await coordinator.setLocalRoute(self.environment.localRouteActive(coordinator.pair.registryServerID))
            }
        }
    }

    /// The device moved to another network.
    func networkChanged() {
        coordinator?.networkChanged()
    }

    /// The detail page of a video that plays from the server opened.
    func noteDetailOpened() { note(.detail) }

    /// A Play, a Resume or an autoplay was committed.
    func notePlayCommitted() { note(.play) }

    private func note(_ intent: SiloDirect.Intent) {
        Task {
            // Only the account in use reports intent: a client that waits to
            // be closed after an account switch stays idle.
            guard let coordinator = self.coordinator,
                  case .identified(coordinator.pair, _) = await self.environment.resolve() else { return }
            await coordinator.noteIntent(intent)
        }
    }

    // MARK: - Connection path

    /// The Connection path of the account in use on this device: the choice
    /// kept for it, whether or not it has a client.
    var connectionPath: DirectConnectionPath {
        _ = pathRevision
        return environment.accountInUse().map(environment.connectionPath) ?? .automatic
    }

    /// The server refused to enroll this device because the account holds
    /// the most devices it may.
    var deviceLimitReached: Bool { coordinator?.deviceLimitReached ?? false }

    /// Posted, with this object, when ``setConnectionPath(_:)`` changed the
    /// choice of the account in use to Direct only: last, after its client,
    /// where it has one, was given the choice. A plan that plays from the
    /// saved address is then one the device may no longer play, and its
    /// player replaces it. The choice may have changed again by the time
    /// this is heard, so a listener reads it afresh.
    static let directOnlyChosen = Notification.Name("silo.directConnections.directOnlyChosen")

    /// Saves the choice of the account in use and hands it to its client,
    /// which enrolls the device again with it. Returns once the server holds
    /// that enrollment (or a short wait has passed), so a start that follows
    /// is advised and planned for the new choice.
    ///
    /// An account with no client keeps the choice too, and its client is
    /// made with it: the switch back to Automatic must work exactly where
    /// Direct is unavailable.
    func setConnectionPath(_ path: DirectConnectionPath) async {
        guard let account = environment.accountInUse() else { return }
        let changed = environment.connectionPath(account) != path
        if changed {
            environment.saveConnectionPath(path, account)
            pathRevision += 1
        }
        if let coordinator, coordinator.pair.account == account, coordinator.connectionPath != path {
            await coordinator.setConnectionPath(path)
            await coordinator.waitUntilEnrolled(with: path)
        }
        // Said last: what a player asks on hearing it is advised for the
        // new choice.
        if changed, path == .directOnly {
            NotificationCenter.default.post(name: Self.directOnlyChosen, object: self)
        }
    }

    /// Whether `owner`'s account is set to Direct only on this device. Such
    /// a device plays over the direct path or the Local route and nothing
    /// else; the player checks each load, since the client raises no action
    /// for a regular plan (contract v1, step 7.5).
    ///
    /// The answer is the choice kept for the account, with or without a
    /// client. A temporary playback identity belongs to another device and
    /// is no saved account of this one, so it is held to none.
    func isDirectOnly(for owner: CapturedOrdinaryRequestAuth) -> Bool {
        guard owner.credentialOwner != .temporary,
              let localAccountID = owner.account.localAccountId else { return false }
        let account = AccountSelection(serverId: owner.account.serverId, localAccountId: localAccountID)
        return environment.connectionPath(account) == .directOnly
    }

    /// Whether `owner`'s account may play nothing but the direct path now:
    /// it is set to Direct only and the Local route to its server is not in
    /// use.
    private func playsOnlyDirect(_ owner: CapturedOrdinaryRequestAuth) -> Bool {
        isDirectOnly(for: owner) && !environment.localRouteActive(owner.account.serverId)
    }

    // MARK: - Speed test

    /// Whether **Test speed** as `owner` measures the direct path too.
    func measuresDirectSpeed(for owner: CapturedOrdinaryRequestAuth) -> Bool {
        coordinator(serving: owner)?.measuresDirectSpeed ?? false
    }

    /// Whether an automatic test as `owner` should measure both paths: the
    /// account has a direct path now, or with `waitsForPath` shortly, and no
    /// comparison of `network` stands.
    func needsRouteComparison(for owner: CapturedOrdinaryRequestAuth, network: String,
                              waitsForPath: Bool) async -> Bool {
        guard let coordinator = coordinator(serving: owner),
              environment.routeComparison(coordinator.pair.account, network) == nil else { return false }
        return await coordinator.hasDirectPathToMeasure(waits: waitsForPath)
    }

    /// Whether an Automatic start of `account` takes the regular path on the
    /// network in use: playback on the direct one kept stalling there, or the
    /// last comparison found the regular one much faster.
    private func prefersRegularPath(for account: AccountSelection) -> Bool {
        let network = environment.network()
        return environment.directStalled(account, network)
            || environment.routeComparison(account, network)?.prefersRegular == true
    }

    /// Whether a play of `owner`'s that keeps stalling on the direct path
    /// should go on over the regular one. Not on a Direct-only device, and
    /// not where a speed test found the regular path too slow for media of
    /// `kbps`. The protocol of the regular path has no part in it: the engine
    /// leaves a slow path for HTTP/1.1 or HTTP/2 only, and an Apple device
    /// cannot turn HTTP/3 off.
    func canLeaveStallingPath(for owner: CapturedOrdinaryRequestAuth, kbps: Int?) -> Bool {
        guard let coordinator = coordinator(serving: owner), coordinator.connectionPath == .automatic else { return false }
        guard let kbps, let comparison = environment.routeComparison(coordinator.pair.account, environment.network())
        else { return true }
        return comparison.regularCarries(kbps: kbps)
    }

    /// Notes for the network in use that playback of `owner`'s kept stalling
    /// on the direct path, so the next starts take the regular one.
    func noteDirectStalled(for owner: CapturedOrdinaryRequestAuth) {
        guard let coordinator = coordinator(serving: owner) else { return }
        environment.saveDirectStalled(true, coordinator.pair.account, environment.network())
        Self.logger.notice("playback kept stalling on the direct path: starts here take the regular one")
    }

    /// The regular path stalls as well, so it is no better here and the next
    /// start may take the direct one again. The note holds without a client,
    /// so forgetting it asks for none.
    func noteRegularStalled(for owner: CapturedOrdinaryRequestAuth) {
        guard owner.credentialOwner != .temporary, let localAccountID = owner.account.localAccountId else { return }
        let account = AccountSelection(serverId: owner.account.serverId, localAccountId: localAccountID)
        environment.saveDirectStalled(false, account, environment.network())
    }

    /// Keeps what a test as `owner` measured on both paths over `network`.
    func record(_ comparison: DirectRouteComparison, network: String, for owner: CapturedOrdinaryRequestAuth) {
        guard let coordinator = coordinator(serving: owner) else { return }
        environment.saveRouteComparison(comparison, coordinator.pair.account, network)
        Self.logger.notice(
            "routes compared: \(comparison.prefersRegular ? "regular is much faster" : "direct", privacy: .public)")
    }

    /// Whether the account in use has a direct path to measure.
    var measuresDirectSpeed: Bool { coordinator?.measuresDirectSpeed ?? false }

    /// The loopback URL of one speed test download of `bytes` over
    /// `owner`'s direct path. Throws ``DirectSpeedTestUnavailable`` when
    /// there is none to measure, and ``DirectSpeedTestNotStarted`` when the
    /// test could not be asked for, as when no client serves `owner` now.
    func openSpeedProbe(bytes: Int, for owner: CapturedOrdinaryRequestAuth) async throws -> URL {
        guard let coordinator = coordinator(serving: owner) else { throw DirectSpeedTestNotStarted() }
        return try await coordinator.openSpeedProbe(bytes: bytes)
    }

    /// Tells `owner`'s Direct connections client of a finished speed test.
    func record(_ test: DirectSpeedTestReading, for owner: CapturedOrdinaryRequestAuth) async {
        await coordinator(serving: owner)?.record(test)
    }

    // MARK: - Playback

    /// The coordinator that serves `owner`: the signed-in account's own,
    /// never a temporary playback identity's, and not one that is being
    /// signed out or waits to be closed after an account switch.
    private func coordinator(serving owner: CapturedOrdinaryRequestAuth) -> DirectConnectionsCoordinator? {
        guard owner.credentialOwner != .temporary, let coordinator,
              coordinator.pair.registryServerID == owner.account.serverId,
              coordinator.pair.localAccountID == owner.account.localAccountId,
              coordinator.pair.baseURL.absoluteString == owner.account.serverURL else { return nil }
        return coordinator
    }

    /// What a start or replan made as `owner` names as its transport. Call
    /// it when the request body is encoded, not earlier, and send the same
    /// answer again with an identical resend.
    ///
    /// With no Direct client for the account the answer is `.unspecified`:
    /// the request names no transport, which is all an older server takes.
    /// Two requests wait for the client first (``clientWait``). A start
    /// made before the account's first capability read has ended waits for
    /// that read, as one made while the app opens does, so it can take the
    /// direct path. And an account that may play only the direct path waits
    /// through one more read: a request without a transport is planned as
    /// regular, which it may not play, so it is told to stop when no client
    /// comes.
    func transportAdvice(for owner: CapturedOrdinaryRequestAuth,
                         choice: PlaybackTransportChoice) async -> PlaybackTransportAdvice {
        if let coordinator = coordinator(serving: owner) {
            return await advice(of: coordinator, for: owner, choice: choice)
        }
        // Playback that never takes the direct path asks nothing of a
        // client. On a Direct-only device its load is refused.
        guard !choice.isFixed else { return .unspecified }
        guard playsOnlyDirect(owner) else {
            // On the Local route nothing takes the direct path.
            // Neither does a start on a network where the regular one is
            // much faster.
            guard choice == .advised, !environment.localRouteActive(owner.account.serverId),
                  let localAccountID = owner.account.localAccountId,
                  !prefersRegularPath(
                    for: AccountSelection(serverId: owner.account.serverId, localAccountId: localAccountID)),
                  awaitsFirstRead(owner) else { return .unspecified }
            await waitForClient(serving: owner, readsAgain: false)
            guard !Task.isCancelled, let coordinator = coordinator(serving: owner) else { return .unspecified }
            return await advice(of: coordinator, for: owner, choice: choice)
        }
        Self.logger.info("direct only: the request waits for the account's client")
        await waitForClient(serving: owner)
        // The caller checks for cancellation and sends nothing.
        guard !Task.isCancelled else { return .unspecified }
        guard let coordinator = coordinator(serving: owner) else {
            // The Local route may have come into use during the wait.
            let stops = playsOnlyDirect(owner)
            Self.logger.notice("direct only: no client came, the request \(stops ? "stops" : "takes the local route", privacy: .public)")
            return stops ? .stop : .unspecified
        }
        return await advice(of: coordinator, for: owner, choice: choice)
    }

    /// `coordinator`'s advice for a request of `owner`'s. What a request may
    /// take turns on whether the Local route is in use, and the client hears
    /// of that on a queued turn, behind any capability read
    /// (``localRouteChanged()``). So it is told here first.
    private func advice(of coordinator: DirectConnectionsCoordinator, for owner: CapturedOrdinaryRequestAuth,
                        choice: PlaybackTransportChoice) async -> PlaybackTransportAdvice {
        let serverID = owner.account.serverId
        // A Direct-only account's advice depends on the route either way,
        // so the client is told whichever way it went.
        if !choice.isFixed, isDirectOnly(for: owner) {
            let localRoute = environment.localRouteActive(serverID)
            Self.logger.info("direct only: the request is advised with local_route=\(localRoute, privacy: .public)")
            await coordinator.setLocalRoute(localRoute)
            return await coordinator.transportAdvice(choice, onlyDirect: !localRoute)
        }
        // Only a request that asks the client can be advised onto the
        // direct path.
        guard choice == .advised || choice == .advisedNow else { return await coordinator.transportAdvice(choice) }
        // Nothing takes the direct path while the Local route is in use
        // (Silo rule 4). A start can wait some seconds for its answer, so
        // the route is looked at before the question and after the answer.
        if environment.localRouteActive(serverID) { await coordinator.setLocalRoute(true) }
        let advice = await coordinator.transportAdvice(choice)
        guard advice == .transport(.direct), environment.localRouteActive(serverID) else { return advice }
        await coordinator.setLocalRoute(true)
        return await coordinator.transportAdvice(.advisedNow)
    }

    /// Whether no capability read has ended yet for `owner`'s saved account,
    /// so the one in flight (or the first, still to come) may make its
    /// client. A temporary playback identity is no saved account and has no
    /// read.
    private func awaitsFirstRead(_ owner: CapturedOrdinaryRequestAuth) -> Bool {
        guard owner.credentialOwner != .temporary, let localAccountID = owner.account.localAccountId else { return false }
        return lastAccountRead != AccountSelection(serverId: owner.account.serverId, localAccountId: localAccountID)
    }

    /// Waits until `owner`'s account has a client, for at most
    /// ``Environment/clientWait``: behind the capability read in flight, as
    /// at app start, and, with `readsAgain`, through one more when that left
    /// none, as after a read that failed. Without it a read is made only
    /// when none has ended for the account. Requests that wait together
    /// share that read. Cancelling the caller ends its wait. The read goes
    /// on either way, so a slow one still makes the client for the next
    /// request.
    private func waitForClient(serving owner: CapturedOrdinaryRequestAuth, readsAgain: Bool = true) async {
        let (finished, finish) = AsyncStream.makeStream(of: Void.self)
        clientWaiters.append(finish)
        if clientWaiters.count == 1 {
            Task {
                await self.enqueue {
                    guard self.coordinator(serving: owner) == nil, readsAgain || self.awaitsFirstRead(owner) else { return }
                    await self.performRefresh(reason: Self.clientWaitReason)
                }
                let waiters = self.clientWaiters
                self.clientWaiters = []
                for waiter in waiters { waiter.finish() }
            }
        }
        let (sleep, limit) = (environment.sleep, environment.clientWait)
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in finished {} }
            group.addTask { try? await sleep(limit) }
            _ = await group.next()
            group.cancelAll()
        }
    }

    /// Opens the `playback_plan` of a start or replan response, exactly as
    /// received. Nil when the account has no Direct client: the plan is then
    /// played as it came. Throws ``PlaybackPlanNotRunnable`` for a Direct
    /// plan the direct path cannot carry.
    ///
    /// `reopening` is for a plan the client listed after its gateway moved:
    /// the open first waits a moment for the direct path to come back.
    func openPlan(_ plan: Data, owner: CapturedOrdinaryRequestAuth,
                  reopening: Bool = false) async throws -> OpenedPlaybackPlan? {
        guard let coordinator = coordinator(serving: owner),
              let opened = try await (reopening ? coordinator.reopenPlan(plan) : coordinator.openPlan(plan))
        else { return nil }
        // Before any player or log sees one of the plan's URLs.
        PlaybackGatewayURL.hideTokens(opened.route.gatewayTokens)
        return opened
    }

    /// Ends the open `route` names, once, from the player that opened it.
    func closePlan(_ route: PlaybackPlanRoute) {
        PlaybackGatewayURL.releaseTokens(route.gatewayTokens)
        Task { await self.coordinator?.closePlan(route.id) }
    }

    /// Names the player that holds `route`'s plan. It is told of each action
    /// the client raises for the plan until the route closes.
    func setPlayer(of route: PlaybackPlanRoute, _ player: @escaping @MainActor (PlaybackPlanAction) -> Void) {
        coordinator?.setPlayer(of: route.id, player)
    }

    /// Which plan plays while the app is in the background: `new` does from
    /// now on, and `old` no longer does. Either may be nil.
    func moveBackgroundMedia(from old: PlaybackPlanRoute?, to new: PlaybackPlanRoute?) {
        Task { await self.coordinator?.moveBackgroundMedia(from: old?.id, to: new?.id) }
    }

    /// Rises each time the gateway routes took a new access token.
    var authorizationGeneration: Int { coordinator?.authorizationGeneration ?? 0 }

    /// Gives the gateway routes the account's access token as it is now, and
    /// returns ``authorizationGeneration`` after that. A player whose media
    /// request the server refused retries when the number has risen since it
    /// loaded.
    func refreshAuthorization() async -> Int {
        await coordinator?.refreshAuthorization() ?? 0
    }

    /// The account got a new access token. Gateway routes send it on the
    /// requests that start from now on.
    func accessTokenRefreshed(registryServerID: String, localAccountID: String?) {
        guard let coordinator, coordinator.pair.registryServerID == registryServerID,
              coordinator.pair.localAccountID == localAccountID else { return }
        Task { _ = await coordinator.refreshAuthorization() }
    }

    /// ``accessTokenRefreshed(registryServerID:localAccountID:)`` for the
    /// token store, which is not on the main actor.
    nonisolated static func accessTokenRefreshed(registryServerID: String, localAccountID: String?) {
        Task { @MainActor in
            shared.accessTokenRefreshed(registryServerID: registryServerID, localAccountID: localAccountID)
        }
    }

    // MARK: - Ending

    /// The account in use may have changed or signed out. Closes a client
    /// that no longer belongs to it. Nothing is fetched and nothing is
    /// withdrawn: the paths that discard credentials call ``signOut`` first,
    /// while the login session can still withdraw. This is what is left for
    /// a session the server ended, whose enrollment the server withdrew.
    func accountChanged() {
        pathRevision += 1
        Task {
            await enqueue {
                guard let pair = self.coordinator?.pair else { return }
                switch await self.environment.resolve() {
                case .temporary:
                    return
                case .signedOut:
                    await self.closeCoordinator()
                case .unidentified(let registryServerID, let localAccountID, _):
                    if pair.registryServerID != registryServerID || pair.localAccountID != localAccountID {
                        await self.closeCoordinator()
                    }
                case .identified(let current, _):
                    if current != pair { await self.closeCoordinator() }
                }
            }
        }
    }

    /// Before an account's credentials are discarded: withdraws the device's
    /// enrollment with the login session and closes the client, in that
    /// order, and makes no client for the account until ``signOutEnded``.
    /// `localAccountID` nil means every account on the server.
    ///
    /// It does not wait behind a refresh in progress: signing out is bounded
    /// by the withdrawal alone. Only the account in use has a client. Another
    /// saved account's enrollment, if it holds one, was made within the last
    /// ten minutes and ends with its lease or with the session's logout,
    /// whichever is first.
    ///
    /// Check the caller's removal or login guard in the same main-actor
    /// turn that detaches the client. A refusal leaves existing routes up.
    @discardableResult
    func signOut(registryServerID: String, localAccountID: String?, expectedGeneration: UUID? = nil,
                 onlyIf: @MainActor () -> Bool = { true }) async -> Bool {
        guard !Task.isCancelled, onlyIf() else { return false }
        let signOut = SignOut(registryServerID: registryServerID, localAccountID: localAccountID)
        signOuts.append(signOut)
        #if DEBUG
        Self.signOutBeganForTesting?(registryServerID)
        #endif
        retry?.cancel()
        retry = nil
        let pending = withdrawals.filter { signOut.covers($0.pair) }
        if let coordinator, signOut.covers(coordinator.pair) {
            coordinator.beginSignOut()
            forgetClient()
            let task = Task { await coordinator.signOut(expectedGeneration: expectedGeneration) }
            withdrawals.append((coordinator.pair, task))
            await task.value
            withdrawals.removeAll { $0.task == task }
        }
        for withdrawal in pending { await withdrawal.task.value }
        return true
    }

    /// The sign-out ``signOut`` began has finished, or was refused and left
    /// the account signed in. Must follow each ``signOut`` that returned true.
    /// A refused one gets its client back from the read this starts.
    func signOutEnded(registryServerID: String, localAccountID: String?) {
        let signOut = SignOut(registryServerID: registryServerID, localAccountID: localAccountID)
        guard let index = signOuts.firstIndex(of: signOut) else { return }
        signOuts.remove(at: index)
        Task { await refresh(reason: "sign_out_ended") }
    }

    /// ``signOutEnded`` for a caller that is not on the main actor, such as a
    /// `defer`.
    nonisolated static func signOutEnded(registryServerID: String, localAccountID: String?) {
        Task { @MainActor in
            shared.signOutEnded(registryServerID: registryServerID, localAccountID: localAccountID)
        }
    }

    private func isSigningOut(_ pair: DirectConnectionsCoordinator.Pair) -> Bool {
        signOuts.contains { $0.covers(pair) }
    }

    private func closeCoordinator() async {
        guard let coordinator else { return }
        forgetClient()
        await coordinator.close()
    }

    /// Drops the client and what was read for it: the account that comes
    /// into use next, the same one included, has its first read to make.
    private func forgetClient() {
        coordinator = nil
        lastAccountRead = nil
        lastProfileRead = nil
    }

    private func enqueue(_ work: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        tail = task
        await task.value
    }
}

// MARK: - Live environment

extension DirectConnections.Environment {
    static let live = DirectConnections.Environment(
        resolve: { await DirectConnections.liveResolution() },
        learn: { missing in
            switch missing {
            case .serverID:
                guard let server = ServerRegistry.shared.activeServer else { return }
                await AuthService.shared.refreshVerifiedServerId(for: server)
            case .accountID:
                // A verified account read binds the account ID to the session.
                _ = try? await AuthService.shared.currentAccount()
            case .address:
                return
            }
        },
        server: LiveDirectConnectionsServer(),
        makeEngine: { baseURL, deviceID, storageKey in
            try await SiloDirectClient(baseURL: baseURL, deviceID: deviceID, storageKey: storageKey)
        },
        deviceID: { AppleDeviceIdentity.current.id },
        accountInUse: {
            AccountScope.current.map { AccountSelection(serverId: $0.serverId, localAccountId: $0.localAccountId) }
        },
        connectionPath: { DirectConnectionPathStore().path(for: $0) },
        saveConnectionPath: { DirectConnectionPathStore().set($0, for: $1) },
        routeComparison: { DirectRouteComparisonStore().comparison(for: $0, network: $1) },
        saveRouteComparison: { DirectRouteComparisonStore().set($0, for: $1, network: $2) },
        directStalled: { DirectStallStore().hasStalled(for: $0, network: $1) },
        saveDirectStalled: { stalled, account, network in
            if stalled {
                DirectStallStore().note(for: account, network: network)
            } else {
                DirectStallStore().forget(for: account, network: network)
            }
        },
        network: { BandwidthProbeScheduler.shared.network.key },
        localRouteActive: { LocalRoute.active?.serverID == $0 },
        startPathWait: liveStartPathWait,
        engineRenewal: liveEngineRenewal,
        appIsActive: {
            #if os(macOS)
            // A Mac app stays open behind other windows, and the bundle
            // counts it as in the foreground all the while.
            NSApplication.shared.isActive
            #else
            // The bundle stops the engine itself when the app leaves the
            // foreground, and starts it at the return without being asked
            // twice.
            true
            #endif
        },
        appIsInBackground: {
            #if os(macOS)
            false
            #else
            UIApplication.shared.applicationState == .background
            #endif
        }
    )

    /// ``startPathWait`` for the app. A debug build takes two launch
    /// arguments, for measuring:
    ///
    /// - `-debugDirectStartWait <seconds>`: with 0 a start waits for no
    ///   path, which is how a play that had to start on the regular path is
    ///   made on a network that has a direct one.
    /// - `-debugDirectOnDemand`: no wait, and nothing holds the engine up
    ///   (``liveEngineRenewal``). The engine then runs only as the bundle
    ///   starts it, which is what the app did before it held it up.
    private static var liveStartPathWait: Duration {
        #if DEBUG
        let arguments = CommandLine.arguments
        if arguments.contains("-debugDirectOnDemand") { return .zero }
        if let index = arguments.firstIndex(of: "-debugDirectStartWait"), arguments.indices.contains(index + 1),
           let seconds = Double(arguments[index + 1]), seconds >= 0 {
            return .milliseconds(Int64(seconds * 1000))
        }
        #endif
        return DirectConnectionsCoordinator.startPathWait
    }

    private static var liveEngineRenewal: Duration? {
        #if DEBUG
        if CommandLine.arguments.contains("-debugDirectOnDemand") { return nil }
        #endif
        return DirectEngineLifetime.renewal
    }
}

extension DirectConnections {
    /// Reads the account in use from the token store and the server registry.
    static func liveResolution() async -> Resolution {
        let tokens = TokenStore.shared
        guard let auth = await tokens.captureOrdinaryRequestAuth() else { return .signedOut }
        let durable = await tokens.captureDurableAccountAuth()
        return resolution(
            auth: auth,
            // The two reads are separate turns of the token store: an account
            // ID read for another owner is not this session's.
            accountID: durable.flatMap { $0.request.sameCredentialIdentity(as: auth) ? $0.accountID : nil },
            verifiedServerID: ServerRegistry.shared.entry(with: auth.account.serverId)?.verifiedServerId)
    }

    /// What `auth` allows, given the account ID the server issued it (nil
    /// until a verified account read has bound one) and the `server_id` the
    /// saved server reported (nil until its identity was read).
    nonisolated static func resolution(
        auth: CapturedOrdinaryRequestAuth, accountID: String?, verifiedServerID: String?
    ) -> Resolution {
        guard auth.credentialOwner != .temporary else { return .temporary }
        guard auth.accessToken?.isEmpty == false, let localAccountID = auth.account.localAccountId else {
            return .signedOut
        }
        let registryServerID = auth.account.serverId
        func unidentified(_ missing: MissingIdentity) -> Resolution {
            .unidentified(registryServerID: registryServerID, localAccountID: localAccountID, missing: missing)
        }
        guard let accountID, !accountID.isEmpty else { return unidentified(.accountID) }
        guard let serverID = ServerIdentity.usable(verifiedServerID) else { return unidentified(.serverID) }
        guard let baseURL = URL(string: auth.account.serverURL), baseURL.host != nil else { return unidentified(.address) }
        let pair = DirectConnectionsCoordinator.Pair(
            serverID: serverID, accountID: accountID, baseURL: baseURL,
            registryServerID: registryServerID, localAccountID: localAccountID)
        return .identified(pair, auth: auth.profileId?.isEmpty == false ? auth : nil)
    }
}
