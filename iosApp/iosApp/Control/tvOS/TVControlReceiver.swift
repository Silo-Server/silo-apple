#if os(tvOS)
import Foundation
import Network
import OSLog
import UIKit

/// Serves every SiloControl controller connected to this TV: phones,
/// tablets, and integrations such as Home Assistant. Each controller has its
/// own connection, heartbeat and authorization. The player, the temporary
/// phone identity, the one in-flight handoff and the standby screen are
/// shared by all of them.
@MainActor
@Observable
final class TVControlReceiver {
    static let shared = TVControlReceiver()

    /// One connected controller.
    @MainActor
    private final class Controller {
        let id = UUID()
        /// Order of acceptance; lower is older.
        let sequence: Int
        let session: SiloControlSession
        var readTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        var authWatchdogTask: Task<Void, Never>?
        var missedHeartbeats = 0
        var didReceiveHello = false
        var isAuthorized = false
        var negotiatedVersion: Int?
        var deviceName: String?
        var deviceId: String?
        var serverId: String?
        var serverIdentity: String?
        var features: Set<String> = []
        var passive = false
        /// The temporary identity generation this controller's handoff
        /// produced. A v2 launch needs it to equal the active generation.
        var readyGeneration: UUID?
        /// Server and profile bound when an offer matched the TV's own open
        /// identity, skipping device-login handoff. Verified again against
        /// both active server and profile at launch time.
        var ownIdentityApproval: SiloControlReceiverPolicy.OwnIdentityApproval?
        /// Display title from the controller's latest handoff offer, carried
        /// into the upcoming launch so the TV names the title immediately.
        var pendingOfferTitle: String?
        var lastOfferId: String?
        var commandBudget = SiloControlReceiverPolicy.CommandBudget()
        var receipts = SiloControlReceiptLog()
        private var revision: Int64 = 0
        private var writingProgress = false
        private var pendingProgress: SiloControlPlaybackState?

        /// `channel` goes to a controller that knows channels.
        func publish(_ snapshot: SiloControlPlaybackState, channel: SiloControlPlaybackState?, periodic: Bool = false) {
            publish(supports(SiloControlFeature.liveTV) ? channel ?? snapshot : snapshot, periodic: periodic)
        }

        /// Only the periodic playhead sample may be replaced. Every command,
        /// first frame and title change still uses the transport's ordered FIFO.
        private func publish(_ snapshot: SiloControlPlaybackState, periodic: Bool) {
            var state = snapshot
            receipts.resetIfChanged(session: state.sessionId)
            if !supports(SiloControlFeature.contextActions) { state.contextActions = nil }
            if supports(SiloControlFeature.commandReceipt) {
                revision += 1
                state.revision = revision
            }
            guard periodic, supports(SiloControlFeature.commandReceipt) else {
                pendingProgress = nil
                session.enqueue(.state(state))
                return
            }
            pendingProgress = state
            guard !writingProgress else { return }
            writingProgress = true
            Task { [weak self] in
                guard let self else { return }
                defer { writingProgress = false }
                while isAuthorized, let next = pendingProgress {
                    pendingProgress = nil
                    do { try await session.send(.state(next)) }
                    catch { return }
                }
            }
        }

        init(sequence: Int, session: SiloControlSession) {
            self.sequence = sequence
            self.session = session
        }

        func supports(_ feature: String) -> Bool {
            features.contains(feature)
        }

        func summary(isHandingOff: Bool) -> SiloControlReceiverPolicy.ControllerSummary {
            .init(id: id, sequence: sequence, didReceiveHello: didReceiveHello, passive: passive,
                  isAuthorized: isAuthorized, isHandingOff: isHandingOff)
        }
    }

    private struct PendingHandoff: Equatable {
        let controllerId: UUID
        let requestId: String
        let approvalSignal: SiloControlHandoffApprovalSignal?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.controllerId == rhs.controllerId && lhs.requestId == rhs.requestId
        }
    }

    /// Who may reuse the active temporary identity without a new approval:
    /// the connection whose handoff installed it, or whoever presents the
    /// resume token issued to that connection.
    private struct IssuedIdentity {
        let generation: UUID
        var connectionId: UUID?
        let resumeToken: String?
    }

    private var listener: NWListener?
    private var advertisedServerId: String?
    private var advertisedServerName: String?
    private var advertisedServerIdentity: String?
    /// Bumped whenever we intentionally cancel/replace the listener, so its
    /// state handler can tell a system-initiated failure (restart) from our
    /// own teardown (ignore).
    private var listenerGeneration = 0
    /// Mirrors "is a player registered" into the Bonjour TXT record so phones
    /// can see that this TV is playing *before* connecting. A bare connection
    /// with no player takes over the TV screen (standby view), so the phone's
    /// silent auto-reconnect must only target TVs that are actually playing.
    private var isPlaybackAdvertised = false
    /// Internal for tests.
    weak var router: AppRouter?
    private var controllers: [UUID: Controller] = [:]
    private var controllerSequence = 0
    private(set) var standbyState: TVControlStandbyState?
    /// Active remote-playback start or item switch, observed by `PlayerView`
    /// and `TVMainTabView` so transition feedback appears with zero delay and
    /// bridges cross-profile player swaps without flashing Home or Standby.
    private(set) var remoteTransition: TVRemotePlaybackTransition?
    private var transitionTimeoutTask: Task<Void, Never>?
    /// True while an approved handoff is closing an outgoing player before
    /// installing the replacement identity, so `unregisterPlayer` keeps
    /// `remoteTransition` alive across the swap.
    private var isSwappingIdentityForHandoff = false
    private var stateTask: Task<Void, Never>?
    private var handoffTask: Task<Void, Never>?
    private var pendingHandoff: PendingHandoff?
    private var issuedIdentity: IssuedIdentity?
    /// Session teardown of a player a handoff stopped. Kept apart from the
    /// handoff, so a replacement handoff still waits for it.
    private var playerCleanupTask: Task<Void, Never>?
    private var readyTimeoutTask: Task<Void, Never>?
    /// The phone heard that it can play, and its launch is still to come.
    private struct AwaitedLaunch {
        let controllerId: UUID
        let offerId: String
        /// The login that was lent for it. Nil under the TV's own profile.
        let generation: UUID?
    }
    private var awaitedLaunch: AwaitedLaunch?
    private static let heartbeatInterval: Duration = .seconds(3)
    private static let maxMissedHeartbeats = 3      // ~9–12s of silence ⇒ dead
    private static let authGracePeriod: Duration = .seconds(5)
    private static let readyTimeout: Duration = .seconds(60)
    /// How long a launch under the TV's own profile is awaited. The phone may
    /// wait for the stop of its own channel first. Internal for tests.
    @ObservationIgnored var ownLaunchLimit: Duration = .seconds(30)
    private static let transitionTimeout: Duration = .seconds(25)
    private static let handoffPostReadyTransitionTimeout: Duration = .seconds(10)
    private static let maxOfferTitleLength = 140
    private weak var playerViewModel: PlayerViewModel?
    private var playerContentId: String?
    private var playerHandoffGeneration: UUID?
    private var pendingPlayerHandoffGeneration: UUID?

    /// A `launch_channel` from its arrival until the channel plays or cannot.
    /// It belongs to the TV, like a title: its phone can leave meanwhile.
    private struct ChannelLaunch {
        /// The connection that is told what comes of it.
        let controllerId: UUID
        let deviceId: String?
        let requestId: String
        /// The handoff offer before it, which a cancel answers.
        let offerId: String?
        /// The channel a failure goes back to. Nil where none played.
        let before: LiveTVChannel?
        /// Finds the channel. What plays is left alone until it is found.
        var search: Task<Void, Never>?
        var limit: Task<Void, Never>?

        /// Also on a new connection, which the same phone opens after a lost link.
        @MainActor func isFrom(_ controller: Controller) -> Bool {
            controllerId == controller.id || (deviceId != nil && deviceId == controller.deviceId)
        }
    }
    private var channelLaunch: ChannelLaunch?
    /// The login and profile this TV plays under.
    private struct ChannelOwner: Equatable {
        let serverId: String?
        let login: CredentialOwnerSnapshot?
        let generation: UUID?

        @MainActor static var current: ChannelOwner {
            ChannelOwner(serverId: RemotePlaybackIdentityManager.shared.effectiveServerId,
                         login: TokenStore.shared.ownerSnapshot,
                         generation: RemotePlaybackIdentityManager.shared.activeIdentity?.generationID)
        }
    }
    /// The temporary identity a channel plays under, from its launch until it
    /// closes. Programs, changes of channel and refused starts leave it.
    private var channelGeneration: UUID?
    /// A launch ends with what comes of it. This is only for one that the
    /// player tries again and again. A source alone may take 45 seconds.
    private static let channelLaunchLimit: Duration = .seconds(90)
    /// What of the channel a controller, or this receiver, acts on at once.
    private struct ChannelFacts: Equatable {
        var viewing: LiveTVViewing?
        var phase = LiveTVStreamPlayer.Phase.idle
        var isPaused = false
        var isPlaying = false
        var canSeek = false
        var isOnScreen = false
        var hasComeUp = false
        var failure: LiveTVStreamPlayer.ControlFailure?
        var launchFailure: LiveTVStreamPlayer.ControlFailure?
    }
    private var channelFacts = ChannelFacts()
    /// The viewing that came up last.
    private var lastViewingUp: String?
    private var followsChannel = false
    /// Internal for tests, like the one below.
    @ObservationIgnored var channels: LiveTVStore = .shared
    /// Ends an audiobook, which lives in the app's own player, and waits for
    /// its session to close.
    @ObservationIgnored var closeAudiobook: () async -> Void = {}
    private var stream: LiveTVStreamPlayer { channels.stream }
    private var isChannelOn: Bool { stream.channel != nil }
    /// A terminally rejected handoff does not need a best-effort logout, but
    /// player teardown is asynchronous. Carry its exact generation through
    /// `unregisterPlayer` so a replacement handoff is never treated as the
    /// rejected one.
    private var rejectedPlayerHandoffGeneration: UUID?
    private nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "control.receiver"
    )

    /// Poster and synopsis for the playing title, sent with its state.
    private let nowPlayingMetadata = SiloControlNowPlayingMetadataResolver()

    private init() {
        nowPlayingMetadata.onChange = { [weak self] in self?.broadcastState() }
    }

    func start(router: AppRouter) {
        self.router = router
        if !followsChannel {
            followsChannel = true
            followChannel()
        }
        guard let server = ServerRegistry.shared.activeServer else {
            stop()
            return
        }
        let serverId = RemotePlaybackIdentityManager.shared.effectiveServerId ?? server.id
        let serverName = RemotePlaybackIdentityManager.shared.effectiveServerName ?? server.displayName
        let serverIdentity = RemotePlaybackIdentityManager.shared.effectiveServerIdentity
        if listener != nil,
           advertisedServerId == serverId,
           advertisedServerName == serverName,
           advertisedServerIdentity == serverIdentity {
            return
        }

        stop()
        startListener(serverId: serverId, serverName: serverName, serverIdentity: serverIdentity)
    }

    private func startListener(serverId: String, serverName: String, serverIdentity: String?) {
        listenerGeneration += 1
        let generation = listenerGeneration

        let device = AppleDeviceIdentity.current
        var record: [String: String] = [
            "v": String(SiloControlProtocol.version),
            "name": device.name,
            "id": device.id,
            "server": serverId,
            "serverName": serverName,
            "playing": isPlaybackAdvertised ? "1" : "0"
        ]
        // Lets a phone signed in at another address of the same deployment
        // list this TV. Older phones ignore the key.
        if let serverIdentity {
            record["serverIdentity"] = serverIdentity
        }
        let txt = NWTXTRecord(record)

        do {
            let listener = try NWListener(using: SiloControlSession.tlsParameters())
            listener.service = NWListener.Service(
                // Let Bonjour register the system device name when UIKit
                // only supplies the product name. Keep TXT for older phones.
                name: device.name == "Apple TV" ? nil : device.name,
                type: SiloControlProtocol.serviceType,
                txtRecord: txt
            )
            // Remote's roster names this TV the same way.
            listener.serviceRegistrationUpdateHandler = { change in
                guard case .add(.service(let name, _, _, _)) = change else { return }
                SiloRemoteRoomName.registered(name)
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    await self?.accept(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.listenerGeneration == generation else { return }
                    switch state {
                    case .failed(let error):
                        Self.logger.error("control listener failed: \(String(describing: error), privacy: .public)")
                        self.scheduleListenerRestart()
                    case .cancelled:
                        // We bump the generation before cancelling ourselves, so a
                        // current-generation cancel is the system tearing us down
                        // (e.g. after suspension) — recover the advertisement.
                        self.scheduleListenerRestart()
                    default:
                        break
                    }
                }
            }
            listener.start(queue: .main)
            self.listener = listener
            advertisedServerId = serverId
            advertisedServerName = serverName
            advertisedServerIdentity = serverIdentity
        } catch {
            Self.logger.error("failed to start control listener: \(String(describing: error), privacy: .public)")
        }
    }

    private func scheduleListenerRestart() {
        listener = nil
        advertisedServerId = nil
        advertisedServerName = nil
        advertisedServerIdentity = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.listener == nil, let router = self.router else { return }
            self.start(router: router)
        }
    }

    /// Rebuilds the Bonjour advertisement with an updated `playing` TXT flag.
    /// Recreating the listener does not disturb the accepted control session.
    private func setPlaybackAdvertised(_ playing: Bool) {
        guard isPlaybackAdvertised != playing else { return }
        isPlaybackAdvertised = playing
        refreshAdvertisement()
    }

    private func refreshAdvertisement() {
        guard listener != nil,
              let serverId = RemotePlaybackIdentityManager.shared.effectiveServerId else { return }
        let serverName = RemotePlaybackIdentityManager.shared.effectiveServerName ?? "Silo"
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
        startListener(
            serverId: serverId,
            serverName: serverName,
            serverIdentity: RemotePlaybackIdentityManager.shared.effectiveServerIdentity
        )
    }

    func stop() {
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
        advertisedServerId = nil
        advertisedServerName = nil
        advertisedServerIdentity = nil
        for id in Array(controllers.keys) {
            closeController(id, reason: nil, sendClose: false)
        }
        clearRemoteTransition()
        // What played before goes on.
        if let launch = takeChannelLaunch() { closeUnfinished(launch) }
    }

    /// The TV's own Disconnect (standby screen button or Menu). Closes every
    /// controller that put the standby screen up; passive ones (integrations,
    /// silent auto-resume) never did and stay connected.
    func disconnectRemoteControl() {
        cancelOpeningChannel()
        for controller in controllers.values where !controller.passive {
            closeController(controller.id, reason: SiloControlCloseReason.tvDisconnected)
        }
    }

    func temporaryAuthExpired(expected event: SessionExpiryEvent) {
        let expectedGenerationID = event.account.credentialGenerationID
        guard event.disposition == .temporarySessionExpired,
              RemotePlaybackIdentityManager.shared.activeIdentity?.generationID == expectedGenerationID else {
            return
        }
        rejectedPlayerHandoffGeneration = expectedGenerationID
        // Everyone watching loses the title, not only the phone that lent it.
        broadcast(.error(SiloControlErrorMessage(
            code: "temporary_session_expired",
            message: "The phone profile session expired." // i18n-ignore: sent to the phone, English (D44)
        )))
        // A channel hands it back once its stop is answered.
        let hadPlayer = playerViewModel != nil || isChannelOn
        stopRemotePlayback()
        if !hadPlayer {
            Task { @MainActor [weak self] in
                guard await RemotePlaybackIdentityManager.shared.end(
                    expectedGenerationID: expectedGenerationID,
                    notifyServer: false
                ) else { return }
                if self?.rejectedPlayerHandoffGeneration == expectedGenerationID {
                    self?.rejectedPlayerHandoffGeneration = nil
                }
                self?.refreshAdvertisement()
                self?.reconcileAuthorization()
            }
        }
    }

    func registerPlayer(_ viewModel: PlayerViewModel, contentId: String) {
        // Only a channel has no title to name.
        if contentId.isEmpty {
            registerChannelPlayer(viewModel)
            return
        }
        // A player replaced inside a kept cover can appear before the one it
        // replaces disappears, whose unregister then does nothing. Take over
        // what that player would have handed on, without announcing a stop
        // in between: a quietly reconnected phone disconnects on idle. This
        // reads the stored generation, since the outgoing view model is held
        // weakly and may already be gone.
        if playerViewModel !== viewModel,
           case .handToNextPlayer(let generation) = SiloControlReceiverPolicy.playerExit(
               playerGeneration: playerHandoffGeneration,
               activeGeneration: RemotePlaybackIdentityManager.shared.activeIdentity?.generationID,
               presentationIsUp: true
           ) {
            pendingPlayerHandoffGeneration = generation
        }
        disarmReadyTimeout()
        playerViewModel?.onSiloControlStateChange = nil
        playerViewModel = viewModel
        playerContentId = contentId
        playerHandoffGeneration = pendingPlayerHandoffGeneration
        pendingPlayerHandoffGeneration = nil
        viewModel.onSiloControlStateChange = { [weak self] in
            self?.playerStateDidChange()
        }
        if let transition = remoteTransition,
           let targetContentId = transition.contentId,
           targetContentId == contentId,
           !viewModel.isAwaitingFirstFrame {
            clearRemoteTransition()
        }
        refreshStandbyState()
        updateStateTicks()
        broadcastState()
        setPlaybackAdvertised(true)
    }

    func unregisterPlayer(_ viewModel: PlayerViewModel) {
        guard playerViewModel == nil || playerViewModel === viewModel else { return }
        // A library player that leaves as a channel takes its place, or the
        // channel's own. ``channelDidChange(from:)`` has what follows.
        if isChannelOn || viewModel.isLiveChannelPlayback {
            viewModel.onSiloControlStateChange = nil
            if playerViewModel === viewModel { forgetPlayer() }
            return
        }
        let endingGeneration = playerHandoffGeneration
        playerViewModel?.onSiloControlStateChange = nil
        playerViewModel = nil
        playerContentId = nil
        playerHandoffGeneration = nil
        stateTask?.cancel()
        stateTask = nil
        nowPlayingMetadata.track(contentId: nil)
        if !isSwappingIdentityForHandoff, router?.presentedPlayer == nil, pendingHandoff == nil {
            clearRemoteTransition()
        }
        refreshStandbyState()
        broadcastState()
        setPlaybackAdvertised(false)
        switch SiloControlReceiverPolicy.playerExit(
            playerGeneration: endingGeneration,
            activeGeneration: RemotePlaybackIdentityManager.shared.activeIdentity?.generationID,
            presentationIsUp: router?.presentedPlayer != nil
        ) {
        case .keepIdentity:
            break
        case .handToNextPlayer(let generation):
            pendingPlayerHandoffGeneration = generation
        case .endIdentity(let endingGeneration):
            Task { @MainActor [weak self, weak viewModel] in
                await viewModel?.waitForCleanupCompletion()
                // A launch that arrived during the cleanup plays under this
                // identity; ending it now would fail that title.
                await self?.endUnusedIdentity(endingGeneration)
            }
        }
    }

    /// Gives the TV its own identity back, unless something else plays, or is
    /// about to, under `generation`.
    private func endUnusedIdentity(_ generation: UUID) async {
        guard playerHandoffGeneration != generation, pendingPlayerHandoffGeneration != generation,
              channelGeneration != generation else { return }
        let notifyServer = rejectedPlayerHandoffGeneration != generation
        guard await RemotePlaybackIdentityManager.shared.end(
            expectedGenerationID: generation,
            notifyServer: notifyServer
        ) else { return }
        if rejectedPlayerHandoffGeneration == generation {
            rejectedPlayerHandoffGeneration = nil
        }
        refreshAdvertisement()
        reconcileAuthorization()
    }

    // MARK: - Channels

    /// The library player of a scheduled channel. One serves every program, and
    /// the channel, not the player, holds the identity.
    private func registerChannelPlayer(_ viewModel: PlayerViewModel) {
        if playerViewModel !== viewModel { playerViewModel?.onSiloControlStateChange = nil }
        playerViewModel = viewModel
        playerContentId = ""
        playerHandoffGeneration = nil
        viewModel.onSiloControlStateChange = { [weak self] in self?.playerStateDidChange() }
        updateStateTicks()
        broadcastState()
    }

    private func forgetPlayer() {
        playerViewModel?.onSiloControlStateChange = nil
        playerViewModel = nil
        playerContentId = nil
        playerHandoffGeneration = nil
        nowPlayingMetadata.track(contentId: nil)
    }

    /// Internal for tests.
    func followChannel() {
        let stream = stream
        let facts = withObservationTracking {
            ChannelFacts(
                viewing: stream.viewing, phase: stream.phase, isPaused: stream.paused, isPlaying: stream.isPlaying,
                canSeek: stream.canSeek, isOnScreen: stream.isOnScreen, hasComeUp: stream.hasComeUp, failure: stream.controlFailure,
                launchFailure: stream.launchFailure
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.followChannel() }
        }
        guard facts != channelFacts else { return }
        let before = channelFacts
        channelFacts = facts
        channelDidChange(from: before)
    }

    private func channelDidChange(from before: ChannelFacts) {
        let isOn = channelFacts.viewing != nil
        if isOn, before.viewing == nil {
            disarmReadyTimeout()
            channelGeneration = RemotePlaybackIdentityManager.shared.activeIdentity?.generationID
            setPlaybackAdvertised(true)
        }
        if channelFacts.hasComeUp { lastViewingUp = channelFacts.viewing?.id }
        settleChannelLaunch()
        if isOn, channelFacts.isOnScreen { clearRemoteTransition() }
        refreshStandbyState()
        updateStateTicks()
        // A title that takes over says itself what plays. Idle in between
        // would disconnect a phone that reconnected quietly.
        if isOn || router?.presentedPlayer == nil { broadcastState() }
        guard !isOn, before.viewing != nil else { return }
        if router?.presentedPlayer == nil { setPlaybackAdvertised(false) }
        releaseChannelIdentity()
    }

    /// The channel closed: its stop is answered first, then the identity ends.
    private func releaseChannelIdentity() {
        // Another launch already plays under it.
        guard channelLaunch == nil, let generation = channelGeneration else { return }
        channelGeneration = nil
        let stream = stream
        Task { [weak self] in
            // However slow the answer is. Nobody waits for this.
            await stream.settled(within: 60)
            // A new handoff to the same phone has its own time limit.
            guard let self, readyTimeoutTask == nil else { return }
            await endUnusedIdentity(generation)
        }
    }

    private func handleLaunchChannel(_ launch: SiloControlChannelLaunch, from controller: Controller) {
        guard launchNamesEffectiveServer(launch.serverId, from: controller) else { return }
        guard !WatchPartySession.shared.isEngaged else {
            sendError(code: "player_not_ready", message: "The TV is in a Watch Party.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            return
        }
        let earlier = channelLaunch
        guard earlier?.isFrom(controller) ?? true else { return sendLaunchPending(to: controller) }
        let before = channelToGoBackTo()
        // A newer pick of the same phone takes the place of its own, which hears
        // nothing more. One that is open already must not come up any more.
        takeChannelLaunch()
        if let earlier, opens(earlier) { stream.giveUpOpening(for: before) }
        let offeredTitle = controller.pendingOfferTitle
        controller.pendingOfferTitle = nil
        let wasPlaying = isTitleOnScreen || isSwappingIdentityForHandoff || remoteTransition?.kind == .switching
        isSwappingIdentityForHandoff = false
        let owner = ChannelOwner.current
        // From here on the channel holds it, also while it is looked up. A
        // change of channel comes with a handoff too, which set the time limit.
        if let generation = owner.generation { channelGeneration = generation }
        disarmReadyTimeout()
        channelLaunch = ChannelLaunch(
            controllerId: controller.id, deviceId: controller.deviceId, requestId: launch.requestId,
            offerId: controller.lastOfferId, before: before
        )
        if !isChannelOn {
            setRemoteTransition(
                TVRemotePlaybackTransition(
                    kind: wasPlaying ? .switching : .starting, title: offeredTitle,
                    controllerId: controller.id, controllerName: controller.deviceName, contentId: launch.channelId
                ),
                timeout: Self.transitionTimeout
            )
        }
        let viewing = stream.viewing?.id, title = playerViewModel
        channelLaunch?.search = Task { [weak self, channels] in
            let channel = await channels.channelToPlay(launch.channelId) { owner == .current }
            guard !Task.isCancelled, let self, channelLaunch?.requestId == launch.requestId else { return }
            channelLaunch?.search = nil
            // The TV's viewer can have picked another profile meanwhile, also
            // one of the TV's own, which nobody approved this for.
            guard owner == .current else {
                return dropChannelLaunch(message: "The TV changed its profile.") // i18n-ignore: sent to the phone, English (D44)
            }
            // The viewer stopped or changed what was on meanwhile.
            guard viewing == stream.viewing?.id, title === playerViewModel || playerViewModel?.isLiveChannelPlayback == true else {
                clearRemoteTransition()
                return cancelChannelLaunch()
            }
            guard let channel else {
                return dropChannelLaunch(message: "This channel can't be played on this TV.") // i18n-ignore: sent to the phone, English (D44)
            }
            // It left the screen meanwhile, where no player can open.
            guard UIApplication.shared.applicationState != .background,
                  stream.tune(channel, store: channels, requestID: launch.requestId, after: closeTitleForChannel()) else {
                return dropChannelLaunch(code: "player_not_ready", message: "The TV player is not ready yet.") // i18n-ignore: sent to the phone, English (D44)
            }
        }
        channelLaunch?.limit = Task { [weak self] in
            try? await Task.sleep(for: Self.channelLaunchLimit)
            guard !Task.isCancelled, let self, channelLaunch?.requestId == launch.requestId else { return }
            endChannelLaunch(with: .init(code: SiloControlChannelError.unavailable, message: "The channel did not start in time.")) // i18n-ignore: sent to the phone, English (D44)
        }
    }

    /// Only the phone whose channel is opening may ask for something else.
    private func sendLaunchPending(to controller: Controller, answering offerId: String? = nil) {
        let code = "launch_pending", message = "The TV is opening a channel. Try again in a moment." // i18n-ignore: sent to the phone, English (D44)
        if let offerId {
            sendHandoffCancel(offerId, reason: code, message: message, to: controller)
        } else {
            sendError(code: code, message: message, to: controller)
        }
    }

    /// The launch is over, whatever came of it, and nothing of it goes on.
    @discardableResult
    private func takeChannelLaunch() -> ChannelLaunch? {
        defer { channelLaunch = nil }
        channelLaunch?.search?.cancel()
        channelLaunch?.limit?.cancel()
        return channelLaunch
    }

    /// The channel of `launch` is the one in the player, not one that the
    /// viewer picked since, and has yet to come up.
    private func opens(_ launch: ChannelLaunch) -> Bool {
        launch.search == nil && stream.viewing?.requestID == launch.requestId && !stream.hasComeUp
    }

    /// The channel that is on. One that never came up is nothing to go back
    /// to, so a launch on its way passes on its own.
    private func channelToGoBackTo() -> LiveTVChannel? {
        if let channelLaunch, opens(channelLaunch) || stream.isHolding { return channelLaunch.before }
        // One that a failed launch went back to may still be opening again.
        guard stream.controlFailure == nil, !stream.isOpening || stream.viewing?.id == lastViewingUp else { return nil }
        return stream.channel
    }

    /// Stops a library title without giving its identity back: the channel
    /// plays under it. Returns the end of its server session.
    private func closeTitleForChannel() -> Task<Void, Never> {
        let earlier = playerCleanupTask, closeAudiobook = closeAudiobook
        pendingPlayerHandoffGeneration = nil
        router?.presentedPlayer = nil
        let title = playerViewModel.flatMap { $0.isLiveChannelPlayback ? nil : $0 }
        if let title {
            forgetPlayer()
            title.stopAndClose()
        }
        return Task {
            await earlier?.value
            await title?.waitForCleanupCompletion()
            await closeAudiobook()
        }
    }

    /// Nothing was opened for the launch that is on its way.
    private func dropChannelLaunch(code: String = SiloControlChannelError.unavailable, message: String) {
        guard let launch = takeChannelLaunch() else { return }
        clearRemoteTransition()
        failChannelLaunch(launch, code: code, message: message)
        if stream.isHolding { stream.leaveLaunch(for: launch.before, hasFailed: true) }
        guard !isChannelOn, let generation = channelGeneration else { return }
        // Nobody is there to try again.
        guard controllers[launch.controllerId] != nil else { return releaseChannelIdentity() }
        channelGeneration = nil
        // The phone can try again. What plays meanwhile keeps the identity.
        if playerHandoffGeneration != generation {
            armReadyTimeout(generation: generation, controllerId: launch.controllerId)
        }
    }

    private func failChannelLaunch(_ launch: ChannelLaunch, code: String, message: String) {
        guard let controller = controllers[launch.controllerId] else { return }
        sendError(code: code, message: message, to: controller)
    }

    /// Answers the launch on its way once the channel is on the screen, or
    /// cannot play. Its success is the state that goes out after this.
    private func settleChannelLaunch() {
        guard let launch = channelLaunch, launch.search == nil else { return }
        if let refused = stream.refusedViewing, refused.viewing.requestID == launch.requestId {
            // The player went back by itself.
            takeChannelLaunch()
            let failure = LiveTVStreamPlayer.ControlFailure(refused.trouble)
            failChannelLaunch(launch, code: failure.code, message: failure.message)
        } else if stream.viewing?.requestID != launch.requestId {
            cancelChannelLaunch()
        } else if let failure = channelFacts.launchFailure {
            endChannelLaunch(with: failure)
        } else if channelFacts.hasComeUp {
            takeChannelLaunch()
        }
    }

    /// The viewer, or another controller, went elsewhere before the channel came
    /// up. Whoever launched it hears so, and nothing of it starts any more.
    private func cancelChannelLaunch() {
        guard let launch = takeChannelLaunch() else { return }
        if let controller = controllers[launch.controllerId] {
            let message = "The channel was cancelled on the TV." // i18n-ignore: sent to the phone, English (D44)
            if let offer = launch.offerId {
                sendHandoffCancel(offer, reason: SiloControlHandoffCancelReason.controllerCancelled, message: message, to: controller)
            } else {
                sendError(code: SiloControlChannelError.unavailable, message: message, to: controller)
            }
        }
        closeUnfinished(launch)
    }

    /// Whether Back has something to end that a phone is starting.
    var isStarting: Bool { channelLaunch != nil || pendingHandoff != nil || awaitedLaunch != nil || isOpeningTitle }

    /// A title that a phone launched, whose player has yet to come up: what was
    /// on before may still be closing.
    private var isTitleWaiting: Bool { router?.presentedPlayer?.isPhoneLaunch == true && playerViewModel == nil }

    /// The same, until its first picture.
    private var isOpeningTitle: Bool {
        guard let title = router?.presentedPlayer, title.isPhoneLaunch else { return false }
        return isTitleWaiting || remoteTransition?.contentId == title.contentId
    }

    /// Back on the TV, for whoever has it. It ends only what a phone starts,
    /// also when the TV does not show that: what is on stays, a channel that
    /// was replaced comes back, and the phone stays connected.
    /// - Returns: Whether there was something. Otherwise the press is the caller's.
    func cancelStart() -> Bool {
        guard isStarting else { return false }
        cancelOpeningChannel()
        cancelHandoff()
        cancelOpeningTitle()
        return true
    }

    /// Back on the standby screen, for what it showed as `state`: it ends a
    /// start, or disconnects. One that was over just before the press still
    /// counts as a start.
    func goBack(from state: TVControlStandbyState) {
        guard !cancelStart(), state.preparing == nil else { return }
        disconnectRemoteControl()
    }

    private func cancelOpeningTitle() {
        guard isOpeningTitle else { return }
        let controller = remoteTransition?.controllerId.flatMap { controllers[$0] }
        let generation = pendingPlayerHandoffGeneration
        pendingPlayerHandoffGeneration = nil
        stopRemotePlayback()
        if let controller, let offer = controller.lastOfferId { sendHandoffCancelled(offer, to: controller.id) }
        if let generation { Task { await endUnusedIdentity(generation) } }
    }

    private func cancelOpeningChannel() {
        guard channelLaunch != nil else { return }
        clearRemoteTransition()
        cancelChannelLaunch()
    }

    /// Ends a handoff on its way, for a title or a channel, up to the launch
    /// that it is for. A login lent by then goes back.
    private func cancelHandoff() {
        let pending = pendingHandoff, awaited = awaitedLaunch
        guard pending != nil || awaited != nil else { return }
        cancelPendingHandoff()
        if let pending { sendHandoffCancelled(pending.requestId, to: pending.controllerId) }
        guard let awaited else { return }
        disarmReadyTimeout()
        // At once: the launch can be on its way.
        controllers[awaited.controllerId]?.readyGeneration = nil
        controllers[awaited.controllerId]?.ownIdentityApproval = nil
        sendHandoffCancelled(awaited.offerId, to: awaited.controllerId)
        if let generation = awaited.generation { Task { await endUnusedIdentity(generation) } }
    }

    private func sendHandoffCancelled(_ offerId: String, to controllerId: UUID) {
        guard let controller = controllers[controllerId] else { return }
        sendHandoffCancel(offerId, reason: SiloControlHandoffCancelReason.controllerCancelled,
                          message: "It was cancelled on the TV.", to: controller) // i18n-ignore: sent to the phone, English (D44)
    }

    /// Goes back to the channel before `launch`, unless the viewer has gone
    /// elsewhere, and gives back a login that nothing plays under.
    private func closeUnfinished(_ launch: ChannelLaunch, hasFailed: Bool = false) {
        if opens(launch) || stream.isHolding { stream.leaveLaunch(for: launch.before, hasFailed: hasFailed) }
        if !isChannelOn { releaseChannelIdentity() }
    }

    /// The channel is open and came to nothing: says so, and then leaves it.
    private func endChannelLaunch(with failure: LiveTVStreamPlayer.ControlFailure) {
        guard let launch = takeChannelLaunch() else { return }
        clearRemoteTransition()
        failChannelLaunch(launch, code: failure.code, message: failure.message)
        closeUnfinished(launch, hasFailed: true)
    }

    // MARK: - Connections

    /// Internal for tests.
    func accept(_ connection: NWConnection) async {
        let session = SiloControlSession(connection: connection)
        let existing = controllers.values.map { $0.summary(isHandingOff: pendingHandoff?.controllerId == $0.id) }
        switch SiloControlReceiverPolicy.admission(existing: existing) {
        case .admit:
            break
        case .admitEvicting(let id):
            Self.logger.info("control: at controller limit; closing an idle connection")
            closeController(id, reason: SiloControlCloseReason.tooManyControllers)
        case .refuse:
            Self.logger.info("control: at controller limit; refusing a new controller")
            let stream = await session.open()
            try? await session.send(makeHello())
            session.enqueue(.error(SiloControlErrorMessage(
                code: "too_many_controllers",
                message: "Too many devices are controlling this Apple TV. Disconnect one and try again." // i18n-ignore: sent to the phone, English (D44)
            )))
            // The peer's features aren't known yet, but every shipped decoder
            // ignores the `close` payload. Without the reason, a phone that
            // saw `multi_controller` in the hello would forget this TV.
            await session.closeGracefully(reason: SiloControlCloseReason.tooManyControllers)
            withExtendedLifetime(stream) {}
            return
        }

        controllerSequence += 1
        let controller = Controller(sequence: controllerSequence, session: session)
        controllers[controller.id] = controller
        let stream = await session.open()
        // `stop()` may have run while the connection opened.
        guard controllers[controller.id] === controller else {
            await session.close()
            return
        }
        startReadLoop(stream: stream, controller: controller)
        startHeartbeat(controller)
        startAuthWatchdog(controller)

        do {
            try await session.send(makeHello())
        } catch {
            closeController(controller.id, reason: nil, sendClose: false)
        }
    }

    private func startReadLoop(
        stream: AsyncThrowingStream<SiloControlMessage, Error>,
        controller: Controller
    ) {
        let controllerId = controller.id
        // Inherits the main actor, so frames are handled without a hop. A
        // failed stream gets no error frame: the connection is already gone.
        controller.readTask = Task { [weak self] in
            do {
                for try await message in stream {
                    self?.handle(message, from: controllerId)
                }
            } catch {}
            self?.closeController(controllerId, reason: nil, sendClose: false)
        }
    }

    private func handle(_ message: SiloControlMessage, from controllerId: UUID) {
        guard let controller = controllers[controllerId] else { return }
        // NOTE: liveness is reset only on `.pong` (below), not on every inbound
        // message. A `.pong` is the controller's reply to our ping, so it's the
        // only message that proves the controller can still *receive* from us.
        // Resetting on any inbound (e.g. the controller's own pings) would let a
        // half-open connection — controller's receive path dead but its send
        // path alive — keep the session pinned open forever.
        switch message {
        case .hello(let hello):
            handleHello(hello, from: controller)
        case .handoffOffer(let offer):
            guard (controller.negotiatedVersion ?? 0) >= 2, let controllerDeviceId = controller.deviceId else {
                sendHandoffCancel(offer.requestId, reason: "version_unsupported",
                                  message: "Update Silo on both devices to continue.", to: controller) // i18n-ignore: sent to the phone, English (D44)
                return
            }
            beginHandoff(offer, from: controller, controllerDeviceId: controllerDeviceId)
        case .handoffCancel(let cancel):
            guard let pending = pendingHandoff,
                  pending.controllerId == controller.id,
                  pending.requestId == cancel.requestId else {
                return
            }
            cancelPendingHandoff()
        case .handoffApproved(let approved):
            guard let pending = pendingHandoff,
                  pending.controllerId == controller.id,
                  pending.requestId == approved.requestId else {
                return
            }
            pending.approvalSignal?.signalApproved()
        case .launch(let launch):
            guard mayLaunch(controller) else { return }
            handleLaunch(launch, from: controller)
        case .launchChannel(let launch):
            guard mayLaunch(controller) else { return }
            handleLaunchChannel(launch, from: controller)
        case .control(let command):
            guard controller.isAuthorized else {
                sendError(code: "unauthorized", message: "Connect with a matching Silo account first.", to: controller) // i18n-ignore: sent to the phone, English (D44)
                return
            }
            handleControl(command, from: controller)
        case .unsupportedControl(let name):
            // An older v2 controller sent a command this build retired (e.g.
            // `set_hdr_enabled`). Drop it silently rather than replying with
            // `.error`: the phone renders an error frame as a user-visible
            // banner and abandons a silent auto-resume, so a stale button on
            // an old remote would look like a broken connection. Ignoring it
            // matches what the user sees anyway — nothing happens.
            Self.logger.info("control: ignoring unsupported command \(name, privacy: .public)")
        case .presence(let presence):
            guard controller.didReceiveHello else { return }
            controller.passive = presence.passive
            refreshStandbyState()
        case .unsupported(let type):
            // A newer controller sent a message type this build predates.
            // Drop it silently, for the same reason as `.unsupportedControl`.
            Self.logger.info("control: ignoring unsupported message type \(type, privacy: .public)")
        case .ping:
            controller.session.enqueue(.pong)
        case .pong:
            controller.missedHeartbeats = 0
        case .state, .error, .handoffChallenge, .handoffReady, .commandReceipt:
            break
        case .close:
            closeController(controller.id, reason: nil, sendClose: false)
        }
    }

    /// Whether `controller` may start anything under what the TV plays as now.
    /// It hears why not.
    private func mayLaunch(_ controller: Controller) -> Bool {
        guard controller.isAuthorized else {
            sendError(code: "unauthorized", message: "Connect with a matching Silo account first.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            return false
        }
        guard (controller.negotiatedVersion ?? 0) >= 2 else { return true }
        let ownServer = ServerRegistry.shared.activeServer
        guard SiloControlReceiverPolicy.canLaunch(
            readyGeneration: controller.readyGeneration,
            activeGeneration: RemotePlaybackIdentityManager.shared.activeIdentity?.generationID,
            ownIdentityApproval: controller.ownIdentityApproval,
            currentOwnServerId: ownServer?.id,
            currentOwnServerIdentity: ownServer?.verifiedServerId,
            currentOwnProfileId: ServerRegistry.shared.activeProfileId
        ) else {
            sendError(code: "handoff_required", message: "Prepare the phone profile before playing.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            return false
        }
        return true
    }

    private func handleHello(_ hello: SiloControlHello, from controller: Controller) {
        guard !controller.didReceiveHello else { return }
        // Read first, so even a refusal below can carry a close reason.
        controller.features = Set(hello.features ?? [])
        guard hello.role == .phone,
              let version = SiloControlProtocol.negotiatedVersion(with: hello.supportedVersions),
              let serverId = hello.serverId, !serverId.isEmpty else {
            sendError(code: "version_unsupported", message: "Update Silo on both devices to continue.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            closeController(controller.id, reason: SiloControlCloseReason.unauthorized)
            return
        }
        controller.didReceiveHello = true
        controller.negotiatedVersion = version
        controller.authWatchdogTask?.cancel(); controller.authWatchdogTask = nil
        controller.deviceName = hello.deviceName
        controller.deviceId = hello.deviceId
        controller.serverId = serverId
        controller.serverIdentity = ServerIdentity.usable(hello.serverIdentity)
        controller.passive = hello.passive == true

        let matchesServer = RemotePlaybackIdentityManager.shared.controllerMatchesEffectiveServer(
            serverId: serverId,
            serverIdentity: controller.serverIdentity
        )
        // A v2 cross-server controller may stay connected, unauthorized,
        // to complete server-mediated identity handoff.
        guard matchesServer || version >= 2 else {
            sendError(code: "server_mismatch",
                      message: "This Apple TV is connected to a different Silo server.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            closeController(controller.id, reason: SiloControlCloseReason.unauthorized)
            return
        }

        // The device's older sockets are ones it has abandoned. Only a
        // connection the TV keeps replaces them, so a refused hello can't
        // knock out a working one.
        let replaced = SiloControlReceiverPolicy.connectionsReplaced(
            byHelloFrom: hello.deviceId,
            on: controller.id,
            existing: controllers.values.map { (id: $0.id, deviceId: $0.deviceId) }
        )
        for id in replaced {
            closeController(id, reason: SiloControlCloseReason.replaced)
        }

        controller.isAuthorized = matchesServer
        guard matchesServer else { return }
        refreshStandbyState()
        updateStateTicks()
        sendState(to: controller)
    }

    // MARK: - Handoff

    private func beginHandoff(
        _ offer: SiloControlHandoffOffer,
        from controller: Controller,
        controllerDeviceId: String
    ) {
        let manager = RemotePlaybackIdentityManager.shared
        guard offer.serverIdMatchesURL,
              !offer.profileId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendHandoffCancel(
                offer.requestId,
                reason: RemotePlaybackIdentityManager.HandoffError.invalidOffer.cancelReason,
                message: RemotePlaybackIdentityManager.HandoffError.invalidOffer.localizedDescription,
                to: controller
            )
            return
        }
        let activeGeneration = manager.activeIdentity?.generationID
        let issued = issuedIdentity.flatMap { $0.generation == activeGeneration ? $0 : nil }
        let allowReuse = SiloControlReceiverPolicy.mayReuseIdentity(
            offerMatchesIdentity: manager.matches(offer, controllerDeviceId: controllerDeviceId),
            identityConnection: issued?.connectionId,
            connection: controller.id,
            issuedResumeToken: issued?.resumeToken,
            offeredResumeToken: offer.resumeToken
        )
        // Before it has any effect. Another profile would end the channel that
        // opens, also its own phone's.
        if let channelLaunch, !channelLaunch.isFrom(controller)
            || !(allowReuse || isForOwnIdentity(offer, from: controller)) {
            return sendLaunchPending(to: controller, answering: offer.requestId)
        }
        // A handoff stops what is on screen before the swap, so consent is
        // asked here, not at launch, and checked again before the stop.
        let canConfirm = controller.supports(SiloControlFeature.replaceConfirmation)
        let knowsChannels = controller.supports(SiloControlFeature.liveTV)
        if let nowPlaying = titleNeedingConsent(for: offer, canConfirm: canConfirm, knowsChannels: knowsChannels) {
            sendReplaceConfirmationRequired(offer.requestId, nowPlaying: nowPlaying, to: controller)
            return
        }

        if let pending = pendingHandoff, pending.controllerId != controller.id,
           let other = controllers[pending.controllerId] {
            sendHandoffCancel(
                pending.requestId,
                reason: SiloControlHandoffCancelReason.superseded,
                message: "\(controller.deviceName ?? "Another device") started playing on this TV.", // i18n-ignore: sent to the phone, English (D44)
                to: other
            )
        }
        cancelPendingHandoff()
        let approvalSignal = controller.supports(SiloControlFeature.handoffApproved)
            ? SiloControlHandoffApprovalSignal()
            : nil
        let pending = PendingHandoff(
            controllerId: controller.id,
            requestId: offer.requestId,
            approvalSignal: approvalSignal
        )
        pendingHandoff = pending
        let cleanOfferTitle = Self.sanitizedOfferTitle(offer.title)
        controller.pendingOfferTitle = cleanOfferTitle
        controller.lastOfferId = offer.requestId

        let controllerId = controller.id
        let controllerName = controller.deviceName

        handoffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var showedHandoffTransition = false
            do {
                // Fast path: when the phone targets the exact server and
                // profile already open on this TV (with no borrowed identity
                // active), answer immediately and skip device-login handoff.
                let hasTempScope = await TokenStore.shared.getTemporaryScope() != nil
                let isSignedIn = (await TokenStore.shared.getAccessToken())?.isEmpty == false
                guard self.pendingHandoff == pending,
                      let liveController = self.controllers[controllerId] else {
                    return
                }
                if !hasTempScope, isSignedIn, self.isForOwnIdentity(offer, from: liveController),
                   let ownServer = ServerRegistry.shared.activeServer {
                    self.pendingHandoff = nil
                    self.handoffTask = nil
                    self.completeOwnIdentityHandoff(offer: offer, ownServer: ownServer, for: liveController)
                    return
                }

                let ready = try await manager.prepare(
                    offer: offer,
                    controllerDeviceId: controllerDeviceId,
                    controllerDeviceName: controllerName,
                    allowReuse: allowReuse,
                    approvalSignal: approvalSignal,
                    onFullHandoff: { [weak self] in
                        guard let self, self.pendingHandoff == pending else { return }
                        showedHandoffTransition = true
                        self.setRemoteTransition(
                            TVRemotePlaybackTransition(
                                kind: self.isTitleOnScreen ? .switching : .starting,
                                title: cleanOfferTitle,
                                controllerId: controllerId,
                                controllerName: controllerName,
                                contentId: nil
                            ),
                            timeout: Self.transitionTimeout
                        )
                    },
                    beforeActivation: { [weak self] in
                        guard let self else { return }
                        // Another controller may have started a title while
                        // the server approved this one.
                        if let nowPlaying = self.titleNeedingConsent(
                            for: offer, canConfirm: canConfirm, knowsChannels: knowsChannels
                        ) {
                            throw ReplaceConfirmationRequired(nowPlaying: nowPlaying)
                        }
                        // Or a channel, which opens under the identity of now.
                        guard self.channelLaunch == nil else { throw LaunchPending() }
                        try await self.stopPlaybackBeforeIdentitySwap()
                    }
                ) { [weak self] challenge in
                    guard let self,
                          self.pendingHandoff == pending,
                          let session = self.controllers[controllerId]?.session else {
                        throw CancellationError()
                    }
                    try await session.send(.handoffChallenge(challenge))
                }

                let generation = manager.activeIdentity?.generationID
                guard self.pendingHandoff == pending,
                      let controller = self.controllers[controllerId],
                      let generation else {
                    self.isSwappingIdentityForHandoff = false
                    if showedHandoffTransition { self.clearRemoteTransition() }
                    // The controller left or was superseded after approval.
                    // A fresh identity nobody can launch under is handed back;
                    // a reused one may still be playing. This task can be
                    // cancelled by now, and would not get that far.
                    if !ready.reused, let generation {
                        Task { await self.endUnusedIdentity(generation) }
                    }
                    return
                }
                self.pendingHandoff = nil
                self.handoffTask = nil
                self.completeHandoff(
                    ready,
                    generation: generation,
                    for: controller,
                    keepTransition: showedHandoffTransition
                )
            } catch is CancellationError {
                self.isSwappingIdentityForHandoff = false
                if showedHandoffTransition, self.pendingHandoff == nil {
                    self.clearRemoteTransition()
                }
                return
            } catch {
                self.isSwappingIdentityForHandoff = false
                if showedHandoffTransition { self.clearRemoteTransition() }
                guard let controller = self.controllers[controllerId] else { return }
                if let refusal = error as? ReplaceConfirmationRequired {
                    self.sendReplaceConfirmationRequired(offer.requestId, nowPlaying: refusal.nowPlaying, to: controller)
                } else if error is LaunchPending {
                    self.sendLaunchPending(to: controller, answering: offer.requestId)
                } else {
                    self.sendHandoffCancel(
                        offer.requestId,
                        reason: (error as? RemotePlaybackIdentityManager.HandoffError)?.cancelReason
                            ?? "handoff_failed",
                        message: error.localizedDescription,
                        to: controller
                    )
                }
                if self.pendingHandoff == pending {
                    self.pendingHandoff = nil
                    self.handoffTask = nil
                }
            }
        }
    }

    /// The offer names the server and the profile that this TV has open as its
    /// own, with nothing borrowed. Whether it is signed in there is not asked.
    private func isForOwnIdentity(_ offer: SiloControlHandoffOffer, from controller: Controller) -> Bool {
        let ownServer = ServerRegistry.shared.activeServer
        return SiloControlReceiverPolicy.canUseOwnIdentity(
            authorizedAtHello: controller.isAuthorized && ServerRegistry.serversMatch(
                serverId: controller.serverId, verifiedServerId: controller.serverIdentity,
                serverId: ownServer?.id, verifiedServerId: ownServer?.verifiedServerId
            ),
            holdsTemporaryIdentity: RemotePlaybackIdentityManager.shared.activeIdentity != nil,
            signedIn: true,
            ownServerId: ownServer?.id,
            ownServerIdentity: ownServer?.verifiedServerId,
            ownProfileId: ServerRegistry.shared.activeProfileId,
            offerServerId: offer.serverId,
            offerServerIdentity: offer.serverIdentity,
            offerProfileId: offer.profileId
        )
    }

    private func completeOwnIdentityHandoff(
        offer: SiloControlHandoffOffer,
        ownServer: ServerEntry,
        for controller: Controller
    ) {
        for other in controllers.values where other.id != controller.id {
            other.readyGeneration = nil
            other.ownIdentityApproval = nil
        }
        controller.readyGeneration = nil
        controller.ownIdentityApproval = SiloControlReceiverPolicy.OwnIdentityApproval(
            serverId: ownServer.id,
            serverIdentity: ownServer.verifiedServerId,
            profileId: offer.profileId
        )
        let expiresAt = Date().addingTimeInterval(24 * 60 * 60).ISO8601Format()
        controller.session.enqueue(.handoffReady(SiloControlHandoffReady(
            requestId: offer.requestId,
            serverId: offer.serverId,
            profileId: offer.profileId,
            sessionExpiresAt: expiresAt,
            reused: true
        )))
        disarmReadyTimeout()
        awaitedLaunch = AwaitedLaunch(controllerId: controller.id, offerId: offer.requestId, generation: nil)
        readyTimeoutTask = Task { [weak self, ownLaunchLimit] in
            try? await Task.sleep(for: ownLaunchLimit)
            guard !Task.isCancelled else { return }
            self?.disarmReadyTimeout()
        }
    }

    private func completeHandoff(
        _ ready: SiloControlHandoffReady,
        generation: UUID,
        for controller: Controller,
        keepTransition: Bool = false
    ) {
        // Readiness is this controller's alone: an earlier controller's
        // launch must never play under this profile.
        for other in controllers.values where other.id != controller.id {
            other.readyGeneration = nil
            other.ownIdentityApproval = nil
        }
        controller.readyGeneration = generation
        controller.ownIdentityApproval = nil
        controller.isAuthorized = true

        var resumeToken: String?
        if controller.supports(SiloControlFeature.resumeToken) {
            resumeToken = issuedIdentity.flatMap { $0.generation == generation ? $0.resumeToken : nil }
                ?? SiloControlReceiverPolicy.makeResumeToken()
        }
        issuedIdentity = IssuedIdentity(generation: generation, connectionId: controller.id, resumeToken: resumeToken)

        refreshAdvertisement()
        // A cross-server identity changes the effective server under the
        // other controllers.
        reconcileAuthorization()
        if keepTransition, let current = remoteTransition {
            setRemoteTransition(current, timeout: Self.handoffPostReadyTransitionTimeout)
        }
        var reply = ready
        reply.resumeToken = resumeToken
        controller.session.enqueue(.handoffReady(reply))
        armReadyTimeout(generation: generation, controllerId: controller.id)
        awaitedLaunch = AwaitedLaunch(controllerId: controller.id, offerId: ready.requestId, generation: generation)
    }

    /// Stops what is playing, waits for its server session to close, then ends
    /// an earlier phone's identity. An approved handoff runs this just before
    /// it installs the phone's identity, including for a title the TV started
    /// under its own account: the player's stop rides on the identity it
    /// started under, so after the swap it is refused and the session lingers
    /// beside the phone's.
    private func stopPlaybackBeforeIdentitySwap() async throws {
        let manager = RemotePlaybackIdentityManager.shared
        isSwappingIdentityForHandoff = true
        if let player = playerViewModel {
            stopRemotePlayback(preserveTransition: true)
            // Chained, so a stop a cancelled handoff left running is still awaited.
            let earlierCleanup = playerCleanupTask
            playerCleanupTask = Task {
                await earlierCleanup?.value
                await player.waitForCleanupCompletion()
            }
        } else if manager.activeIdentity != nil {
            stopRemotePlayback(preserveTransition: true)
        }
        // A live stream has no registered library model. Its grant still
        // belongs to the outgoing profile.
        let stream = stream
        await stream.stopBeforeSwitch {}
        await stream.settled(within: RemotePlaybackIdentityManager.channelStopLimit)
        await closeAudiobook()
        // Also covers a stop an earlier, replaced handoff started.
        if let cleanup = playerCleanupTask {
            await cleanup.value
            if playerCleanupTask == cleanup { playerCleanupTask = nil }
        }
        try Task.checkCancellation()
        // Something started playing on the TV meanwhile; swapping the identity
        // now would strand that player's session instead.
        guard playerViewModel == nil, stream.channel == nil else { throw PlaybackStartedDuringHandoff() }
        if manager.activeIdentity != nil {
            await manager.end()
        }
    }

    private struct PlaybackStartedDuringHandoff: LocalizedError {
        var errorDescription: String? { "The TV started playing something else. Try again." }
    }

    private struct LaunchPending: Error {}

    private struct ReplaceConfirmationRequired: Error {
        let nowPlaying: SiloControlNowPlayingSummary
    }

    /// What `offer` would replace without its user's consent, or nil when
    /// the handoff may go ahead.
    private func titleNeedingConsent(
        for offer: SiloControlHandoffOffer,
        canConfirm: Bool,
        knowsChannels: Bool
    ) -> SiloControlNowPlayingSummary? {
        let nowPlaying = nowPlayingSummary(knowsChannels: knowsChannels)
        let needsConsent = SiloControlReceiverPolicy.needsReplaceConfirmation(
            titleOnScreen: isTitleOnScreen,
            playingUnderOfferedProfile: isPlaying(underProfileOf: offer),
            replaceConfirmed: SiloControlReceiverPolicy.confirmationCovers(
                onScreenContentId: nowPlaying.contentId,
                replaceConfirmed: offer.replaceConfirmed == true,
                replacingContentId: offer.replacingContentId
            ),
            controllerCanConfirm: canConfirm
        )
        return needsConsent ? nowPlaying : nil
    }

    private func sendReplaceConfirmationRequired(
        _ requestId: String,
        nowPlaying: SiloControlNowPlayingSummary,
        to controller: Controller
    ) {
        sendHandoffCancel(
            requestId,
            reason: SiloControlHandoffCancelReason.replaceConfirmationRequired,
            message: "\(nowPlaying.profileName ?? "Someone") is watching \(nowPlaying.title) on this TV.", // i18n-ignore: sent to the phone, English (D44)
            nowPlaying: nowPlaying,
            to: controller
        )
    }

    /// Hands back an identity nobody launched under. Runs whether or not the
    /// controller that asked for it is still connected: a phone that leaves
    /// after `handoff_ready` must not leave its profile on the TV.
    private func armReadyTimeout(generation: UUID, controllerId: UUID) {
        disarmReadyTimeout()
        readyTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.readyTimeout)
            guard let self, !Task.isCancelled else { return }
            self.readyTimeoutTask = nil
            self.awaitedLaunch = nil
            guard RemotePlaybackIdentityManager.shared.activeIdentity?.generationID == generation,
                  !self.isTitleOnScreen, self.channelLaunch == nil else { return }
            guard await RemotePlaybackIdentityManager.shared.end(expectedGenerationID: generation) else { return }
            self.pendingPlayerHandoffGeneration = nil
            self.refreshAdvertisement()
            self.reconcileAuthorization()
            guard let controller = self.controllers[controllerId] else { return }
            self.sendError(code: "launch_timeout",
                           message: "No content was launched, so the temporary profile was restored.", // i18n-ignore: sent to the phone, English (D44)
                           to: controller)
            // A cross-server controller can't do anything else here.
            if !controller.isAuthorized {
                self.closeController(controllerId, reason: SiloControlCloseReason.launchTimeout)
            }
        }
    }

    private func disarmReadyTimeout() {
        readyTimeoutTask?.cancel()
        readyTimeoutTask = nil
        awaitedLaunch = nil
    }

    private func cancelPendingHandoff() {
        handoffTask?.cancel()
        handoffTask = nil
        pendingHandoff = nil
        isSwappingIdentityForHandoff = false
        if remoteTransition?.contentId == nil {
            clearRemoteTransition()
        }
    }

    /// A title or a channel is on screen or on its way there.
    private var isTitleOnScreen: Bool {
        playerViewModel != nil || router?.presentedPlayer != nil || isChannelOn
    }

    /// Whether what is on screen plays under the profile `offer` names. The
    /// TV plays under the temporary identity when one is active, else under
    /// its own saved profile.
    private func isPlaying(underProfileOf offer: SiloControlHandoffOffer) -> Bool {
        if let identity = RemotePlaybackIdentityManager.shared.activeIdentity {
            return identity.profileId == offer.profileId && ServerRegistry.serversMatch(
                serverId: identity.serverId, verifiedServerId: identity.serverIdentity,
                serverId: offer.serverId, verifiedServerId: offer.serverIdentity
            )
        }
        guard let server = ServerRegistry.shared.activeServer,
              let profileId = ServerRegistry.shared.activeProfileId else { return false }
        return profileId == offer.profileId && ServerRegistry.serversMatch(
            serverId: server.id, verifiedServerId: server.verifiedServerId,
            serverId: offer.serverId, verifiedServerId: offer.serverIdentity
        )
    }

    /// An older phone hears of a channel what it always has: the library title of
    /// a scheduled one, and the name of a live one.
    private func nowPlayingSummary(knowsChannels: Bool) -> SiloControlNowPlayingSummary {
        let channel = knowsChannels ? stream.controlState(store: channels) : nil
        let state = channel ?? playerViewModel?.makeSiloControlPlaybackState(contentId: playerContentId)
        let identity = RemotePlaybackIdentityManager.shared.activeIdentity
        let startedByPhone = identity != nil
            && (playerHandoffGeneration == identity?.generationID || channelGeneration == identity?.generationID)
        // Under a borrowed identity only its own name is right. Phones that
        // don't send one (Android today) leave it nil, and the prompt then
        // says "Someone" rather than naming the TV's own profile.
        let profileName = identity.map(\.profileName) ?? CurrentProfileStore.shared.profile?.name
        return SiloControlNowPlayingSummary(
            // The next program on a channel must not ask again.
            contentId: channel?.channel?.id ?? state?.contentId ?? playerContentId ?? stream.channel?.id,
            title: state?.title ?? stream.channel?.displayName ?? "a title", // i18n-ignore: sent to the phone (D44, D50)
            subtitle: state?.subtitle,
            profileName: profileName,
            controllerName: startedByPhone ? identity?.controllerDeviceName : nil
        )
    }

    // MARK: - Launch and control

    private func launchNamesEffectiveServer(_ serverId: String, from controller: Controller) -> Bool {
        // The launch names the phone's registry key; the identity learned
        // from its hello lets a same-deployment phone on another address
        // launch without a handoff having renamed the effective server.
        let launchIdentity = serverId == controller.serverId
            ? controller.serverIdentity : nil
        guard RemotePlaybackIdentityManager.shared.controllerMatchesEffectiveServer(
            serverId: serverId,
            serverIdentity: launchIdentity
        ) else {
            sendError(code: "server_mismatch",
                      message: "This Apple TV is connected to a different Silo server.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            return false
        }
        return true
    }

    private func handleLaunch(_ launch: SiloControlLaunchRequest, from controller: Controller) {
        guard launchNamesEffectiveServer(launch.serverId, from: controller) else { return }
        guard channelLaunch == nil else { return sendLaunchPending(to: controller) }
        awaitedLaunch = nil
        let playback = launch.playback
        let generation = RemotePlaybackIdentityManager.shared.activeIdentity?.generationID
        let ownServer = ServerRegistry.shared.activeServer
        let launchUsesOwnIdentity = SiloControlReceiverPolicy.canLaunch(
            readyGeneration: nil,
            activeGeneration: generation,
            ownIdentityApproval: controller.ownIdentityApproval,
            currentOwnServerId: ownServer?.id,
            currentOwnServerIdentity: ownServer?.verifiedServerId,
            currentOwnProfileId: ServerRegistry.shared.activeProfileId
        )
        let offeredTitle = controller.pendingOfferTitle
        controller.pendingOfferTitle = nil
        let cachedDetail: ItemDetail? = ResponseCache.shared.get(CacheKey.itemDetail(playback.contentId))
        let transitionTitleForThisLaunch: String? = {
            guard let current = remoteTransition else { return nil }
            if let existingContentId = current.contentId {
                return existingContentId == playback.contentId ? current.title : nil
            }
            return current.controllerId == controller.id ? current.title : nil
        }()
        let resolvedTitle = offeredTitle
            ?? cachedDetail.flatMap(Self.cachedDisplayTitle(for:))
            ?? transitionTitleForThisLaunch
        let wasPlayingOrSwitching = isTitleOnScreen
            || isSwappingIdentityForHandoff
            || remoteTransition?.kind == .switching
        isSwappingIdentityForHandoff = false
        setRemoteTransition(
            TVRemotePlaybackTransition(
                kind: wasPlayingOrSwitching ? .switching : .starting,
                title: resolvedTitle,
                controllerId: controller.id,
                controllerName: controller.deviceName,
                contentId: playback.contentId
            ),
            timeout: Self.transitionTimeout
        )
        standbyState = nil
        if let player = playerViewModel,
           SiloControlReceiverPolicy.canReplaceInPlayer(
               playerGeneration: playerHandoffGeneration, activeGeneration: generation,
               playerIsDisposed: player.needsReplacementForPresentation,
               playerIsWatchParty: player.isWatchPartyPlayback,
               playerIsChannel: player.isLiveChannelPlayback,
               launchUsesOwnIdentity: launchUsesOwnIdentity
           ) {
            disarmReadyTimeout()
            playerContentId = playback.contentId
            player.replaceSiloControlPlayback(playback, titleHint: resolvedTitle)
            DiagnosticsCoordinator.recordBreadcrumb(
                category: .playback, tag: "SiloControl",
                message: "remote playback replaced in existing player" // i18n-ignore: sent to the phone, English (D44)
            )
            broadcastState()
            return
        }
        // Replacing a title: the outgoing player still owns this generation
        // and would end the temporary identity on its way out, just as the
        // incoming player starts loading under it. Hand the generation to
        // the new player instead; the old one tears down without ending it.
        if playerViewModel != nil, playerHandoffGeneration == generation {
            playerHandoffGeneration = nil
        }
        pendingPlayerHandoffGeneration = generation
        router?.presentPlayer(
            contentId: playback.contentId,
            fileId: playback.fileId,
            pinsVersion: playback.pinsVersion == true,
            audioTrackIndex: playback.audioTrackIndex,
            subtitleTrackIndex: playback.subtitleTrackIndex,
            startFromBeginning: playback.startFromBeginning,
            resumePosition: playback.resumePosition,
            posterURL: cachedDetail?.posterUrl,
            backdropURL: cachedDetail?.backdropUrl,
            isPhoneLaunch: true
        )
        // Queue the new presentation before stopping either channel mode.
        // The root waits for both grant retirement and cover dismissal.
        if router?.presentedPlayer != nil {
            // The account may have no stream to spare for both.
            stream.stop(releaseWithin: RemotePlaybackIdentityManager.channelStopLimit)
            refreshStandbyState()
        }
        broadcastSnapshot(.placeholder(contentId: playback.contentId, title: resolvedTitle ?? "Loading", isLoading: true)) // i18n-ignore: sent to the phone, English (D44)
    }

    private func handleControl(_ command: SiloControlCommand, from controller: Controller) {
        let receiptId = controller.supports(SiloControlFeature.commandReceipt) ? command.commandId : nil
        func reply(_ failure: String? = nil, message: String = "", remember: Bool = true) {
            if let receiptId {
                let result = SiloControlCommandReceipt(commandId: receiptId, accepted: failure == nil, code: failure)
                if remember { controller.receipts.record(result) }
                controller.session.enqueue(.commandReceipt(result))
            } else if let failure {
                sendError(code: failure, message: message, to: controller)
            }
        }

        let channel = controller.supports(SiloControlFeature.liveTV) ? stream.viewing : nil
        switch controller.receipts.admit(command, receiptId: receiptId, session: channel?.id ?? playerViewModel?.currentRemoteSessionId,
                                         budget: &controller.commandBudget) {
        case .replay(let prior):
            controller.session.enqueue(.commandReceipt(prior))
            return
        case .ignored:
            return
        case .rateLimited:
            Self.logger.info("control: rate-limiting a controller")
            reply("rate_limited", message: "Too many commands. Slow down and try again.", remember: false) // i18n-ignore: sent to the phone, English (D44)
            return
        case .unusableId:
            sendError(code: "command_failed", message: "The command ID is too long.", to: controller) // i18n-ignore: sent to the phone, English (D44)
            return
        case .playbackChanged:
            reply("command_failed", message: "Playback changed.", remember: false) // i18n-ignore: v2 LAN reply
            return
        case .perform: break
        }
        if command.name == .contextAction && !controller.supports(SiloControlFeature.contextActions) {
            reply("command_failed", message: "Update the remote.") // i18n-ignore: v2 LAN reply
            return
        }
        if command.name == .stop {
            reply()
            stopRemotePlayback()
            return
        }
        if channel != nil {
            do {
                try stream.applyControl(command)
                reply()
                broadcastState()
            } catch {
                reply("command_failed", message: error.localizedDescription)
            }
            return
        }
        guard let playerViewModel else {
            reply("player_not_ready", message: "The TV player is not ready yet.") // i18n-ignore: v2 LAN reply
            return
        }

        let next = playerViewModel.nextUpEpisode
        do {
            try playerViewModel.applySiloControlCommand(command)
            reply()
            if command.name == .playNext || command.name == .contextAction,
               let next, playerViewModel.isStartingNextUp {
                let transition = TVRemotePlaybackTransition(
                    kind: .switching, title: next.remoteTitle, controllerId: controller.id,
                    controllerName: controller.deviceName, contentId: next.contentId
                )
                setRemoteTransition(transition, timeout: Self.transitionTimeout)
                if playerViewModel.isAdvancingShuffle {
                    playerViewModel.onRemoteShuffleResult = { [weak self, weak controller] actual in
                        guard let self, remoteTransition?.id == transition.id else { return }
                        if actual != next.contentId { clearRemoteTransition() }
                        if actual == nil, let controller {
                            sendError(code: "command_failed",
                                      message: AppLanguage.inEnglish { AppLanguage.string(.upNextShuffleContinueFailed) },
                                      to: controller)
                        }
                        broadcastState()
                    }
                }
            }
            broadcastState()
        } catch {
            reply("command_failed", message: error.localizedDescription)
        }
    }

    // MARK: - Teardown and authorization

    /// The one exit for a controller. Closing one never touches playback,
    /// the temporary identity, or the other controllers.
    private func closeController(_ id: UUID, reason: String?, sendClose: Bool = true) {
        guard let controller = controllers.removeValue(forKey: id) else { return }
        controller.isAuthorized = false
        controller.heartbeatTask?.cancel(); controller.heartbeatTask = nil
        controller.authWatchdogTask?.cancel(); controller.authWatchdogTask = nil
        if pendingHandoff?.controllerId == id {
            cancelPendingHandoff()
        }
        // A lent login waits for its time limit.
        if let awaitedLaunch, awaitedLaunch.controllerId == id, awaitedLaunch.generation == nil {
            disarmReadyTimeout()
        }
        // Reuse from here on needs the resume token.
        if issuedIdentity?.connectionId == id {
            issuedIdentity?.connectionId = nil
        }
        refreshStandbyState()
        updateStateTicks()

        let session = controller.session
        let read = controller.readTask
        let wireReason = controller.supports(SiloControlFeature.closeReason) ? reason : nil
        // Send the goodbye BEFORE cancelling the read task. Cancelling the
        // consumer fires the message stream's onTermination, which tears the
        // connection down and races ahead of the `.close` — the peer then
        // sees a bare EOF, reads it as a dropped connection, and instantly
        // auto-reconnects. Stray inbound messages during the goodbye are
        // dropped: the controller is no longer in `controllers`.
        Self.logger.info("control: closing controller sendClose=\(sendClose, privacy: .public) reason=\(reason ?? "none", privacy: .public)")
        Task {
            if sendClose {
                await session.closeGracefully(reason: wireReason)
            } else {
                await session.close()
            }
            read?.cancel()
        }
    }

    /// Stops what is on screen. The player is torn down here rather than from
    /// its view's disappearance: a title started from a TV detail page is a
    /// pushed route, which clearing `presentedPlayer` never dismisses.
    private func stopRemotePlayback(preserveTransition: Bool = false) {
        if !preserveTransition {
            isSwappingIdentityForHandoff = false
            clearRemoteTransition()
        }
        cancelChannelLaunch()
        stream.stop()
        playerViewModel?.onSiloControlStateChange = nil
        playerViewModel?.stopAndClose()
        playerViewModel = nil
        playerContentId = nil
        stateTask?.cancel()
        stateTask = nil
        router?.presentedPlayer = nil
        refreshStandbyState()
        broadcastState()
        setPlaybackAdvertised(false)
    }

    /// Invoked immediately when `PlayerViewModel` updates title, loading,
    /// playing, or error state so the phone updates without waiting for the
    /// 500ms tick and the TV dismisses its remote transition overlay on frame 1.
    private func playerStateDidChange() {
        if let player = playerViewModel, var transition = remoteTransition,
           let targetContentId = transition.contentId,
           targetContentId == player.currentRemoteContentId {
            if player.error != nil || !player.isAwaitingFirstFrame {
                clearRemoteTransition()
            } else {
                let loadedTitle = player.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if (transition.title ?? "").isEmpty, !loadedTitle.isEmpty, loadedTitle != "Loading" {
                    transition.title = loadedTitle
                    remoteTransition = transition
                }
            }
        }
        broadcastState()
    }

    private func setRemoteTransition(_ transition: TVRemotePlaybackTransition, timeout: Duration) {
        transitionTimeoutTask?.cancel()
        remoteTransition = transition
        let transitionId = transition.id
        transitionTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, self.remoteTransition?.id == transitionId else { return }
            self.clearRemoteTransition()
        }
        refreshStandbyState()
    }

    private func clearRemoteTransition() {
        transitionTimeoutTask?.cancel()
        transitionTimeoutTask = nil
        guard remoteTransition != nil else { return }
        remoteTransition = nil
        refreshStandbyState()
    }

    private static func sanitizedOfferTitle(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed.count <= maxOfferTitleLength ? trimmed : String(trimmed.prefix(maxOfferTitleLength))
    }

    private static func cachedDisplayTitle(for detail: ItemDetail) -> String? {
        sanitizedOfferTitle(SiloControlOfferTitle.make(
            type: detail.type, title: detail.title, seriesTitle: sanitizedOfferTitle(detail.seriesTitle),
            seasonNumber: detail.seasonNumber, episodeNumber: detail.episodeNumber,
            episodeLabels: detail.episodeLabels, airDate: detail.airDate
        ))
    }

    /// The standby screen shows while an authorized, non-passive controller
    /// waits (or while a remote launch/switch is bridging a player swap) and
    /// nothing is on screen. It names the newest such controller.
    private func refreshStandbyState() {
        // A channel's cover can still wait for the one before it to close.
        let isOpeningChannel = isChannelOn && remoteTransition != nil && !stream.isOnScreen
        let isWaitingForPlayer = remoteTransition != nil && isTitleWaiting
        guard !isTitleOnScreen || isOpeningChannel || isWaitingForPlayer else {
            standbyState = nil
            return
        }
        let waiting = controllers.values.filter { $0.isAuthorized && !$0.passive }
        let newest = waiting.max(by: { $0.sequence < $1.sequence })
        if let transition = remoteTransition {
            standbyState = TVControlStandbyState(
                controllerName: transition.controllerName ?? newest?.deviceName,
                serverName: RemotePlaybackIdentityManager.shared.effectiveServerName,
                otherControllerCount: max(0, waiting.count - 1),
                preparing: TVControlStandbyState.Preparing(
                    title: transition.title,
                    controllerName: transition.controllerName ?? newest?.deviceName,
                    isSwitching: transition.kind == .switching
                )
            )
            return
        }
        guard let newest else {
            standbyState = nil
            return
        }
        standbyState = TVControlStandbyState(
            controllerName: newest.deviceName,
            serverName: RemotePlaybackIdentityManager.shared.effectiveServerName,
            otherControllerCount: waiting.count - 1
        )
    }

    /// Re-checks every controller against the effective server after the
    /// temporary identity changed (handoff, restore, timeout). Readiness
    /// survives only for the identity still active.
    private func reconcileAuthorization() {
        let manager = RemotePlaybackIdentityManager.shared
        let activeGeneration = manager.activeIdentity?.generationID
        for controller in controllers.values {
            // Its own identity ended (title over, ready timeout, expiry);
            // another controller's handoff clears readiness before this runs.
            let ownIdentityEnded = controller.readyGeneration != nil
                && controller.readyGeneration != activeGeneration
            if controller.readyGeneration != activeGeneration {
                controller.readyGeneration = nil
            }
            if let approval = controller.ownIdentityApproval {
                let ownServer = ServerRegistry.shared.activeServer
                let stillMatchesOwn = activeGeneration == nil
                    && SiloControlReceiverPolicy.canLaunch(
                        readyGeneration: nil,
                        activeGeneration: nil,
                        ownIdentityApproval: approval,
                        currentOwnServerId: ownServer?.id,
                        currentOwnServerIdentity: ownServer?.verifiedServerId,
                        currentOwnProfileId: ServerRegistry.shared.activeProfileId
                    )
                if !stillMatchesOwn {
                    controller.ownIdentityApproval = nil
                }
            }
            guard controller.didReceiveHello else { continue }
            let wasAuthorized = controller.isAuthorized
            controller.isAuthorized = manager.controllerMatchesEffectiveServer(
                serverId: controller.serverId,
                serverIdentity: controller.serverIdentity
            ) || (activeGeneration != nil && controller.readyGeneration == activeGeneration)
            if controller.isAuthorized, !wasAuthorized {
                sendState(to: controller)
            } else if !controller.isAuthorized, wasAuthorized, !ownIdentityEnded {
                sendError(code: "server_mismatch",
                          message: "This Apple TV is now playing from a different Silo server.", // i18n-ignore: sent to the phone, English (D44)
                          to: controller)
            }
        }
        refreshStandbyState()
        updateStateTicks()
    }

    private func startHeartbeat(_ controller: Controller) {
        let controllerId = controller.id
        controller.heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard let self, let controller = self.controllers[controllerId] else { return }
                controller.missedHeartbeats += 1
                if controller.missedHeartbeats > Self.maxMissedHeartbeats {
                    Self.logger.info("control: controller heartbeat timed out; closing it")
                    self.closeController(controllerId, reason: nil, sendClose: false)
                    return
                }
                controller.session.enqueue(.ping)
            }
        }
    }

    private func startAuthWatchdog(_ controller: Controller) {
        let controllerId = controller.id
        controller.authWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.authGracePeriod)
            guard let self, let controller = self.controllers[controllerId], !controller.didReceiveHello else {
                return
            }
            Self.logger.info("control: controller never said hello; closing it")
            self.closeController(controllerId, reason: SiloControlCloseReason.timeout)
        }
    }

    // MARK: - Outbound

    /// Ticks state out only while a title plays and an authorized controller
    /// is listening, so ordinary TV playback runs no timer.
    private func updateStateTicks() {
        guard playerViewModel != nil || isChannelOn, controllers.values.contains(where: \.isAuthorized) else {
            stateTask?.cancel()
            stateTask = nil
            // Nobody to send artwork to, so stop keeping its URL signed.
            nowPlayingMetadata.track(contentId: nil)
            return
        }
        guard stateTask == nil else { return }
        stateTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self?.broadcastState(periodic: true)
            }
        }
    }

    private func currentState() -> SiloControlPlaybackState {
        guard let playerViewModel else {
            nowPlayingMetadata.track(contentId: nil)
            return idleState()
        }
        var state = playerViewModel.makeSiloControlPlaybackState(contentId: playerContentId)
        // Follows the live content ID, so an autoplayed next episode drops
        // the previous title's poster on its first tick.
        nowPlayingMetadata.track(contentId: state.contentId)
        let metadata = nowPlayingMetadata.metadata(for: state.contentId)
        state.posterUrl = metadata?.posterUrl
        state.overview = metadata?.overview
        return state
    }

    /// Built once per tick and shared by every authorized controller.
    private func broadcastState(periodic: Bool = false) {
        guard controllers.values.contains(where: \.isAuthorized) else { return }
        let snapshot = currentState()
        let channel = currentChannelState(snapshot)
        for controller in controllers.values where controller.isAuthorized {
            // Without the channel there is nothing that moves.
            if periodic, playerViewModel == nil, !controller.supports(SiloControlFeature.liveTV) { continue }
            controller.publish(snapshot, channel: channel, periodic: periodic)
        }
    }

    /// What a controller that knows channels gets while one is on. `snapshot`
    /// is the library title of a scheduled one.
    private func currentChannelState(_ snapshot: SiloControlPlaybackState) -> SiloControlPlaybackState? {
        var state = stream.controlState(store: channels)
        if state?.contentId != nil, state?.contentId == snapshot.contentId {
            state?.posterUrl = snapshot.posterUrl
            state?.overview = snapshot.overview
        }
        return state
    }

    /// A title on its way, in place of what is on now.
    private func broadcastSnapshot(_ snapshot: SiloControlPlaybackState) {
        for controller in controllers.values where controller.isAuthorized {
            controller.publish(snapshot, channel: nil)
        }
    }

    private func sendState(to controller: Controller) {
        guard controller.isAuthorized else { return }
        let snapshot = currentState()
        controller.publish(snapshot, channel: currentChannelState(snapshot))
    }

    /// Sends `message` to every authorized controller.
    private func broadcast(_ message: SiloControlMessage) {
        for controller in controllers.values where controller.isAuthorized {
            controller.session.enqueue(message)
        }
    }

    /// Replies go to the controller that caused them, never to the others.
    private func sendError(code: String, message: String, to controller: Controller) {
        controller.session.enqueue(.error(SiloControlErrorMessage(code: code, message: message)))
    }

    private func sendHandoffCancel(
        _ requestId: String,
        reason: String,
        message: String?,
        nowPlaying: SiloControlNowPlayingSummary? = nil,
        to controller: Controller
    ) {
        controller.session.enqueue(.handoffCancel(SiloControlHandoffCancel(
            requestId: requestId,
            reason: reason,
            message: message,
            nowPlaying: nowPlaying
        )))
    }

    private func makeHello() -> SiloControlMessage {
        let device = AppleDeviceIdentity.current
        return .hello(SiloControlHello(
            role: .tv,
            deviceName: device.name,
            deviceId: device.id,
            serverId: RemotePlaybackIdentityManager.shared.effectiveServerId,
            serverName: RemotePlaybackIdentityManager.shared.effectiveServerName,
            supportedVersions: SiloControlProtocol.supportedVersions,
            serverIdentity: RemotePlaybackIdentityManager.shared.effectiveServerIdentity,
            features: SiloControlFeature.receiverFeatures
        ))
    }

    private func idleState() -> SiloControlPlaybackState {
        .placeholder(contentId: nil, title: "Ready", isLoading: false) // i18n-ignore: sent to the phone, English (D44)
    }
}
#endif
