#if os(iOS)
import Foundation
import OSLog
import os
import UIKit

/// Who initiated a connection attempt. Drives how failures surface (user
/// attempts open the remote cover; reconnects and silent auto-resume don't)
/// and whether the session starts in the "silently resumed" state.
enum SiloControlConnectOrigin {
    case user
    case reconnect
    case autoResume
}

/// The last successfully controlled TV, persisted across launches so a
/// relaunched app can silently reattach while that TV is still playing.
private struct PersistedControlTarget: Codable {
    let id: String
    let name: String
    let serverId: String
    let serverName: String?
    var serverIdentity: String? = nil
    /// Nil for targets saved before Rokus could be controlled: all TLS.
    var transport: SiloControlTransport? = nil
    /// `SiloControlTarget.isFollowed`. Nil for one the viewer picked.
    var isFollowed: Bool? = nil
}

/// A Play for the engaged TV, as it was asked for. By the time the TV can take
/// it, someone else may use this phone, or another TV may be connected.
struct SiloControlPick: Equatable {
    let scope: AccountScope?
    let tvId: String?
    /// `SiloControlClient.userEndedSessionCount` at the time.
    let endedSessions: Int
    /// The end of every wait for the TV together.
    let deadline: ContinuousClock.Instant
}

/// A channel that stopped on this phone for the one that the TV was asked for.
struct SiloControlStoppedChannel {
    let channel: LiveTVChannel
    let isPaused: Bool
    let scope: AccountScope?
}

@MainActor
@Observable
final class SiloControlClient {
    let browser = SiloControlBrowser()
    private(set) var activeTarget: SiloControlTarget?
    private(set) var state: SiloControlPlaybackState? {
        didSet {
            if state == nil {
                clock.reset()
                volumeReconciler.clear()
            }
            followChannel()
        }
    }
    private(set) var isConnecting = false
    /// Non-nil from the user's Play / Next tap until the TV begins presenting
    /// the target item (or reports an error / cancels). Keeps the remote and
    /// mini-bar responsive while connect, profile handoff, and initial stream
    /// loading are in flight.
    private(set) var pendingLaunch: SiloControlPendingLaunch? {
        didSet { if pendingLaunch?.channel?.id != oldValue?.channel?.id { followChannel() } }
    }
    /// The channel the TV is on, or on its way to, as this phone's server has it.
    let channelInfo = SiloControlChannelInfo()
    private var channelStep: Task<Void, Never>?
    /// The ``pendingLaunch`` that the server arranges for every room.
    @ObservationIgnored private var roomsLaunch: UUID?
    /// The `launch_channel` the TV has and has not answered. A newer step can
    /// take over ``pendingLaunch`` before that.
    private struct UnansweredChannel {
        let requestId: String
        let offerId: String?
        let deadline = ContinuousClock.now + SiloControlClient.channelStartTimeout
    }
    private var unansweredChannel: UnansweredChannel?
    /// Gives up the channel that plays here, and waits for the server's answer.
    /// The TV may need its stream. Internal for tests.
    @ObservationIgnored var stopChannelHere: () async -> SiloControlStoppedChannel? = {
        let stream = LiveTVStore.shared.stream
        guard let channel = stream.channel else { return nil }
        let stopped = SiloControlStoppedChannel(channel: channel, isPaused: stream.paused, scope: .current)
        stream.stop()
        await stream.settled(within: 5)
        return stopped
    }
    /// The TV did not take the next one. Internal for tests.
    @ObservationIgnored var resumeChannelHere: (SiloControlStoppedChannel, _ notice: LiveTVMessage) -> Void = { stopped, notice in
        let stream = LiveTVStore.shared.stream
        guard stream.channel == nil, stream.tune(stopped.channel, store: .shared) else { return }
        // The small player has room for one line, which says why.
        stream.expanded = false
        if stopped.isPaused { stream.setPaused(true) }
        stream.notice = notice
    }
    /// A title or an audiobook plays on this phone. Set by the root view.
    @ObservationIgnored var playsSomethingHere: () -> Bool = { false }
    /// Until the TV has answered for the channel it stopped for.
    private var stoppedHere: (SiloControlStoppedChannel, for: LiveTVChannel)?
    /// The TV took back its readiness for this launch, which is not out yet.
    private var calledOff: SiloControlHandoffCancel?
    var errorMessage: String?
    /// ``errorMessage`` only says that someone at the TV went back.
    var isCancelledOnTV: Bool { errorMessage == AppLanguage.string(.castRemoteErrorCancelledOnTv) }
    var isShowingRemoteControl = false
    /// A launch waiting for the user to agree to replace another profile's
    /// title on the TV.
    private(set) var pendingReplace: SiloControlPendingReplace?
    private var resumeTokens = SiloControlResumeTokens()
    private let pairingKeys = SiloControlPairingKeys()
    /// The connected TV can mute but not set a volume level (a Roku's
    /// `volume_mute_only`), so the remote shows a mute toggle and leaves the
    /// phone's volume buttons alone.
    private(set) var volumeIsMuteOnly = false
    /// False when the connected TV lists `no_playback_speed` (a Roku).
    private var receiverSupportsSpeed = true
    var supportsPlaybackSpeed: Bool {
        state?.allowsSpeedChanges(receiverSupportsSpeed: receiverSupportsSpeed) == true
    }

    let clock = RemotePlaybackClock()

    /// Skip intervals for the remote's buttons and this phone's system media
    /// controls while it drives another device.
    var skipIntervals: SeekIntervalPair {
        SeekIntervalPreferences.shared.pair(for: .videoRemoteControl)
    }
    @ObservationIgnored private var isObservingSeekIntervals = false
    /// Handlers and skip intervals are set once per attach, not per state
    /// frame; the seek-interval observer keeps the intervals current.
    @ObservationIgnored private var isNowPlayingAttached = false
    /// Attached for a channel, which has no end to seek to.
    @ObservationIgnored private var isNowPlayingLive = false

    private var volumeReconciler = RemoteVolumeReconciler()
    private var commands = SiloControlCommandTracker()
    private var errorUntil: ContinuousClock.Instant?
    private var confirmedVolume: (level: Double, muted: Bool)?

    private let nowPlaying = NowPlayingController()
    private var nowPlayingArtworkTask: Task<Void, Never>?
    private var nowPlayingArtworkContentId: String?
    private var session: SiloControlSession?
    private var readTask: Task<Void, Never>?
    private var connectionId: UUID?
    /// Set once the hello frame for `connectionId` is on the wire. A drop
    /// before that is a failed connect (reported by `connect`'s catch), not a
    /// lost session, so the read loop and heartbeat must not start a
    /// reconnect for it — closing a timed-out pre-hello connection would
    /// otherwise race `fail` and flip a user-visible error into silent
    /// reconnecting.
    private var isHandshakeComplete = false
    /// The TV's hello and handoff replies for `connectionId`. Each connection
    /// gets a new one, and teardown closes it, which fails a launch still
    /// waiting on it.
    private var handshake = SiloControlHandshake()

    private(set) var isReconnecting = false {
        didSet { if !isReconnecting { reconnectSettled.notify() } }
    }
    /// Wakes a Play that is waiting out a reconnect (`launchOnEngagedTV`).
    private let reconnectSettled = SiloControlChangeSignal()
    /// True while a silent foreground auto-resume probe is connected but
    /// playback isn't confirmed yet — the mini-bar stays hidden so an idle
    /// probe never flashes UI the user didn't ask for.
    private(set) var isAutoResuming = false
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var autoResumeTask: Task<Void, Never>?
    private var autoResumeGeneration = 0
    /// Reconnect requested while the app was backgrounded; deferred until the
    /// next foreground so the attempt budget isn't burned against suspended
    /// sockets.
    private var pendingReconnectReason: String?
    /// What the screen shows if the deferred reconnect gives up; nil shows the reason.
    private var pendingReconnectDisplay: String?
    /// The current session was attached silently (auto-resume) and the user
    /// hasn't engaged with it yet. Such a session lets go quietly when the TV
    /// goes idle, so it never flips the TV into the standby takeover screen.
    /// The hello tells the TV so (`passive`); once the user engages, the TV
    /// hears about it through `presence` where it supports that.
    private var sessionIsAutoResumed = false {
        didSet {
            guard oldValue, !sessionIsAutoResumed, isHandshakeComplete,
                  handshake.tvSupports(SiloControlFeature.presence) else { return }
            session?.enqueue(.presence(SiloControlPresence(passive: false)))
        }
    }
    /// Guards against a double-tap on the remote button sending two `.launch`
    /// frames (and presenting the player twice) for the same in-flight
    /// connection.
    private var launchInFlight = false
    private var playAttemptInFlight = false
    private var pendingLaunchTimeoutTask: Task<Void, Never>?
    private var pendingLaunchMetadataTask: Task<Void, Never>?
    private struct CachedOfferedEndpoints {
        let key: String
        let endpoints: [ServerEndpoint]
        let fetchedAt: Date
    }
    private var offeredEndpointsCache: CachedOfferedEndpoints?
    private var offeredEndpointsPrefetchTask: Task<Void, Never>?
    private var offeredEndpointsGeneration: Int = 0
    private static let offeredEndpointsTTL: TimeInterval = 5 * 60
    /// How long an uncached connections read may delay an offer when the TV is
    /// already on the same server or reusing an active identity.
    private static let sameServerEndpointsWait: Duration = .milliseconds(250)
    /// How long an uncached connections read may delay a cross-server offer.
    private static let crossServerEndpointsWait: Duration = .seconds(2)
    /// Safety cap for a sent launch or Next command before clearing the
    /// switching overlay if the TV never reports the item.
    private static let launchStartTimeout: Duration = .seconds(20)
    /// The TV says what comes of a channel, and gives up by itself after 90
    /// seconds. This is for one that is gone.
    private static let channelStartTimeout: Duration = .seconds(100)
    /// Presses of channel up and down this close together settle on the last.
    private static let channelStepSettle: Duration = .milliseconds(300)
    /// Grace window for a same-item restart if an older TV never emits a
    /// loading frame before continuing playback.
    private static let sameItemReloadSettle: Duration = .seconds(2.5)
    private var missedHeartbeats = 0
    private(set) var lastTarget: SiloControlTarget?
    /// Where the remote was before it followed playback to another TV. If the
    /// new connection does not last the first moments, it goes back there.
    private var followedFrom: (target: SiloControlTarget, until: ContinuousClock.Instant)?
    /// Counts the times the viewer picked a TV, pressed Play or let go, so a
    /// follow still under way can tell that it is out of date.
    @ObservationIgnored private var viewerChoices = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var wasBackgroundedWithActiveSession = false
    private static let heartbeatInterval: Duration = .seconds(3)
    private static let maxMissedHeartbeats = 3
    private static let maxReconnectAttempts = 5
    /// How long a single connect (TCP + TLS + hello) may take before it counts
    /// as failed. An outbound `NWConnection` to a TV that's been switched off
    /// parks in `.waiting` indefinitely, so without a deadline a reconnect
    /// attempt — and the "Reconnecting…" bar — would never finish.
    private static let connectTimeout: Duration = .seconds(6)
    /// How long a TV may take to confirm that it plays what was moved there,
    /// and how long the remote can go back afterwards.
    private static let followWait: Duration = .seconds(5)
    /// How long a launch waits for the TV's hello before treating the TV as
    /// too old for a profile handoff. The hello normally arrives right after
    /// connect, long before a launch.
    private static let helloWait: Duration = .seconds(5)
    /// How long a launch waits for each of the TV's handoff replies. Identity
    /// probing on the TV can precede its challenge.
    private static let handoffReplyWait: Duration = .seconds(30)
    private static let persistedTargetKey = "silocontrol.lastTarget"
    /// Reconnect reason for a dropped connection. Stays English: it is
    /// logged and compared; the remote shows `castRemoteErrorLostTv`.
    private static let lostConnection = "Lost connection to the TV."
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "control.client"
    )

    var hasActiveSession: Bool {
        session != nil && activeTarget != nil
    }

    /// The one predicate for "the user has a TV engaged", read by the mode
    /// button, the mini-bar, and playback routing alike so they never
    /// disagree. True through an in-flight reconnect (the user still
    /// considers the TV theirs; a Play then waits for the link instead of
    /// starting on the phone) and false during a silent, still-unconfirmed
    /// auto-resume probe (no UI is showing, so nothing may silently cast).
    var remotePlaybackEngaged: Bool {
        (hasActiveSession && !isAutoResuming) || isReconnecting
    }

    /// The engaged TV's name, kept through a reconnect.
    var engagedTargetName: String? {
        activeTarget?.pickerTitle ?? lastTarget?.pickerTitle
    }

    /// Where `contentId` plays now, if the engaged TV plays it. Its page then
    /// leads to the remote and does not offer to start or resume it.
    func targetName(playing contentId: String?) -> String? {
        // A channel that shows it offers no control over the title.
        guard remotePlaybackEngaged, pendingLaunch == nil, let contentId, state?.contentId == contentId,
              state?.channel == nil else { return nil }
        return SiloRemoteDevices.shared.roomNames(playing: state?.sessionId) ?? engagedTargetName
    }

    /// The TV is playing a title or a channel. A connected TV with nothing on
    /// still publishes state.
    var hasRemotePlayback: Bool { state.map { !$0.isIdle } ?? false }

    /// Whether the engaged TV plays channels. Nil until its hello has said so.
    var takesChannels: Bool? {
        guard remotePlaybackEngaged, handshake.hasHello else { return nil }
        return handshake.tvSupports(SiloControlFeature.liveTV)
    }

    /// What the viewer wants now, for the TV that is engaged now.
    func pickForEngagedTV() -> SiloControlPick {
        SiloControlPick(scope: .current, tvId: (activeTarget ?? lastTarget)?.id, endedSessions: userEndedSessionCount,
                        deadline: .now + Self.launchReconnectWait)
    }

    private func isWanted(_ pick: SiloControlPick) -> Bool {
        pick.scope == .current && pick.endedSessions == userEndedSessionCount
            && (activeTarget ?? lastTarget).map { $0.id == pick.tvId } ?? true
    }

    /// The same, once it is known. Waits out a reconnect, and the hello of this
    /// connection: the one before says nothing about it. Nil when nothing may
    /// come of the pick any more. A TV that did not answer is reported.
    func channelSupport(for pick: SiloControlPick) async -> Bool? {
        while await waitOutReconnect(for: pick) {
            let handshake = handshake, remaining = ContinuousClock.now.duration(to: pick.deadline)
            // Ends at once when this connection does.
            _ = try? await handshake.negotiatedVersion(within: min(Self.helloWait, remaining))
            guard self.handshake === handshake, hasActiveSession, isWanted(pick) else { continue }
            if let takesChannels { return takesChannels }
            reportNoAnswer()
            return nil
        }
        return nil
    }

    private func reportNoAnswer() {
        show(error: (activeTarget ?? lastTarget).map(Self.unreachableMessage(for:)) ?? AppLanguage.string(.castRemoteErrorLostTv))
        isShowingRemoteControl = true
    }

    /// Counts the times the user ended the session (`disconnect`,
    /// `cancelReconnect`), so a Play waiting out a reconnect can tell their
    /// choice from a reconnect that gave up.
    @ObservationIgnored private var userEndedSessionCount = 0

    /// How long a Play tapped during a reconnect waits for the link before
    /// giving up and reporting the failure in the remote cover.
    private static let launchReconnectWait: Duration = .seconds(45)

    /// Launches on the engaged TV, waiting out an in-flight reconnect first.
    /// Returns false when no TV is engaged, so the caller may play locally.
    /// Never falls through to local playback on its own: once the user has a
    /// TV engaged, a failed launch is reported on the remote cover instead.
    @discardableResult
    func launchOnEngagedTV(
        _ request: SiloControlPlaybackRequest,
        replaceConsent: SiloControlReplaceConsent? = nil
    ) async -> Bool {
        await launchOnEngagedTV(.title(request), replaceConsent: replaceConsent)
    }

    @discardableResult
    func launchOnEngagedTV(
        _ play: SiloControlPlay, replaceConsent: SiloControlReplaceConsent? = nil, pick: SiloControlPick? = nil
    ) async -> Bool {
        guard remotePlaybackEngaged else { return false }
        let pick = pick ?? pickForEngagedTV()
        guard await waitOutReconnect(for: pick) else { return true }
        if let channel = play.channel, tuneRooms(to: channel) {
            isShowingRemoteControl = true
            return true
        }
        await launch(play, scope: pick.scope, replaceConsent: replaceConsent, presentRemote: true, pendingLaunchId: nil)
        return true
    }

    /// - Returns: Whether the TV of `pick` is connected. If not, the remote
    ///   says so, unless the pick is not wanted any more.
    private func waitOutReconnect(for pick: SiloControlPick) async -> Bool {
        if isReconnecting { isShowingRemoteControl = true }
        while isReconnecting, isWanted(pick), ContinuousClock.now < pick.deadline, !Task.isCancelled {
            await reconnectSettled.nextChange(before: pick.deadline)
        }
        // The user stopped the reconnect or turned control mode off
        // while this Play waited. That closed the remote, so the Play
        // goes with it: reopening the remote on a reconnect error would
        // undo their choice, and a TV they connected since never asked
        // for this title. Nor did whoever uses the phone now.
        guard isWanted(pick) else { return false }
        if hasActiveSession, ContinuousClock.now < pick.deadline { return true }
        if errorMessage == nil {
            errorMessage = lastTarget.map { AppLanguage.string(.remoteErrorReconnectFailed($0.pickerTitle)) }
                ?? AppLanguage.string(.remoteErrorReconnectFailedUnnamed)
        }
        isShowingRemoteControl = true
        return false
    }

    /// The viewer chose the TV for a title, and it had left while they were asked.
    func reportEngagedTVLeft() {
        errorMessage = AppLanguage.string(.castRemoteErrorLostTv)
        isShowingRemoteControl = true
    }

    @discardableResult
    func connect(
        to target: SiloControlTarget,
        origin: SiloControlConnectOrigin = .user,
        allowCrossServer: Bool = false
    ) async -> Bool {
        guard ServerRegistry.shared.activeServer != nil else {
            errorMessage = AppLanguage.string(.castRemoteErrorChooseServer)
            return false
        }
        var target = pairingKeys.pinned(target)
        if origin == .user { target.isFollowed = false }
        let targetsActiveServer = target.targetsActiveServer
        guard targetsActiveServer || (allowCrossServer && !target.transport.isRoku && target.protocolVersion >= 2) else {
            errorMessage = AppLanguage.string(.castRemoteErrorDifferentServer)
            return false
        }

        switch origin {
        case .user:
            viewerChoices += 1
            reconnectTask?.cancel()
            reconnectTask = nil
            isReconnecting = false
            pendingReconnectReason = nil
            pendingReconnectDisplay = nil
            cancelAutoResumeProbe()
            isAutoResuming = false
            sessionIsAutoResumed = false
        case .reconnect:
            break
        case .autoResume:
            sessionIsAutoResumed = true
        }

        // Picked by the viewer, a TV the remote went to by itself is dialed
        // anew: that connection was never their choice.
        if activeTarget?.id == target.id, session != nil, activeTarget?.isFollowed == target.isFollowed {
            errorMessage = nil
            return true
        }

        let attempt = UUID()
        let closing = tearDown(.session, goodbye: true)
        connectionId = attempt
        state = nil
        activeTarget = nil
        await closing?.value
        guard connectionId == attempt, !Task.isCancelled else { return false }

        Self.logger.info("control: connecting origin=\(String(describing: origin), privacy: .public) transport=\(target.transport.rawValue, privacy: .public)")
        isConnecting = true
        errorMessage = nil
        activeTarget = target
        lastTarget = target
        state = nil
        volumeIsMuteOnly = false
        receiverSupportsSpeed = true
        // Connecting alone doesn't take over the screen — the mini-bar surfaces
        // the session. The full remote only auto-presents once content launches
        // (see `launch()`) or when the user taps the mini-bar.

        guard let session = makeSession(for: target) else {
            fail(Self.pairingNeededMessage(for: target), connectionId: nil, quiet: origin != .user)
            return false
        }
        let connectionId = UUID()
        self.session = session
        self.connectionId = connectionId
        handshake = SiloControlHandshake()
        isHandshakeComplete = false
        let stream = await session.open()
        guard self.connectionId == connectionId else {
            await session.close()
            return false
        }
        startReadLoop(stream: stream, connectionId: connectionId)

        let hello = makeHello(passive: sessionIsAutoResumed)
        do {
            try await Self.withDeadline(
                Self.connectTimeout,
                onTimeout: { await session.close() }
            ) {
                try await session.send(hello)
            }
        } catch {
            let message = error is SiloControlConnectTimeout
                ? Self.unreachableMessage(for: target)
                : error.localizedDescription
            fail(message, connectionId: connectionId, quiet: origin != .user)
            await session.close()
            return false
        }
        guard self.connectionId == connectionId, self.session != nil else { return false }
        isHandshakeComplete = true
        startHeartbeat(connectionId: connectionId)
        isConnecting = false
        if targetsActiveServer {
            persistLastTarget(target)
        }
        if let server = ServerRegistry.shared.activeServer {
            prefetchOfferedEndpoints(for: server)
        }
        return true
    }

    /// Nil for a Roku whose pairing key this phone does not have.
    private func makeSession(for target: SiloControlTarget) -> SiloControlSession? {
        switch target.transport {
        case .tls:
            return SiloControlSession(endpoint: target.endpoint)
        case .plain:
            return SiloControlSession(rokuEndpoint: target.endpoint, sealing: nil)
        case .sealed:
            return pairingKeys.key(for: target).map {
                SiloControlSession(rokuEndpoint: target.endpoint, sealing: SiloControlSealedChannel(key: $0))
            }
        }
    }

    /// The connected TV's ID if it plays `session`, for a move that starts
    /// there. Moving its playback is engaging with the TV, so a silent session
    /// does not let go of it once it falls idle.
    func engage(playing session: String) -> String? {
        guard hasActiveSession, state?.sessionId == session else { return nil }
        sessionIsAutoResumed = false
        return activeTarget?.id
    }

    /// Takes the remote along once playback this phone moved off the TV it
    /// controls runs on `device`.
    func follow(_ device: SiloRemoteDevice, from source: String) async {
        guard device.isTV, let session = device.sessionId, activeTarget?.id == source else { return }
        let choices = viewerChoices
        let found = await browser.target(within: .seconds(5)) {
            SiloControlBrowser.match(device, in: $0.filter(\.targetsActiveServer), leaving: source)
        }
        guard let found, viewerChoices == choices else { return }
        await follow(to: found, playing: session)
    }

    /// Another TV can have the same name, so `target` is asked first, over a
    /// connection of its own. Until it names `session`, the TV in control, the
    /// remembered one and a reconnect all stay as they are. That is no proof:
    /// the TV tells `session` to every phone on its server. So the remote may
    /// go there, but the phone does not sign that TV in
    /// (`SiloControlTarget.isFollowed`). Internal for tests.
    func follow(to target: SiloControlTarget, playing session: String) async {
        guard let previous = activeTarget else { return }
        let choices = viewerChoices, target = pairingKeys.pinned(target)
        guard let confirmed = await confirm(target, plays: session) else { return }
        // The viewer may have picked a TV, pressed Play or let go meanwhile.
        guard viewerChoices == choices, activeTarget?.id == previous.id, hasActiveSession, !isReconnecting,
              pendingLaunch == nil else {
            await confirmed.session.closeGracefully()
            return
        }
        Self.logger.info("control: following moved playback to the TV that confirmed it")
        takeOver(confirmed, to: target)
        followedFrom = (previous, .now + Self.followWait)
    }

    /// A connection to a TV that named the session it was asked about.
    private struct ConfirmedConnection {
        let session: SiloControlSession
        let inbound: AsyncThrowingStream<SiloControlMessage, Error>
        /// The TV's hello and that state.
        let heard: [SiloControlMessage]
    }

    /// Asks `target` whether it plays `playing`. Nothing but a passive hello
    /// goes out to it. Any other answer, silence or a close is a no.
    private func confirm(_ target: SiloControlTarget, plays playing: String) async -> ConfirmedConnection? {
        guard let session = makeSession(for: target) else { return nil }
        let inbound = await session.open()
        let hello = makeHello(passive: true)
        let heard = try? await Self.withDeadline(Self.followWait, onTimeout: { await session.close() }) {
            () -> [SiloControlMessage]? in
            try await session.send(hello)
            var greeting: SiloControlMessage?
            for try await message in inbound {
                switch message {
                case .hello: greeting = message
                case .state(let state) where state.sessionId == playing: return [greeting, message].compactMap { $0 }
                case .ping: session.enqueue(.pong)
                case .close: return nil
                default: break
                }
            }
            return nil
        }
        guard let heard = heard ?? nil else {
            await session.closeGracefully()
            return nil
        }
        return ConfirmedConnection(session: session, inbound: inbound, heard: heard)
    }

    /// Makes `confirmed` the connection in control, in one step, so nothing can
    /// be sent to a TV that has not confirmed.
    private func takeOver(_ confirmed: ConfirmedConnection, to target: SiloControlTarget) {
        tearDown(.session, goodbye: true)
        let connectionId = UUID()
        session = confirmed.session
        self.connectionId = connectionId
        handshake = SiloControlHandshake()
        isHandshakeComplete = true
        var target = target
        target.isFollowed = true
        activeTarget = target
        lastTarget = target
        state = nil
        errorMessage = nil
        volumeIsMuteOnly = false
        receiverSupportsSpeed = true
        confirmed.heard.forEach { handle($0, connectionId: connectionId) }
        if handshake.tvSupports(SiloControlFeature.presence) {
            confirmed.session.enqueue(.presence(SiloControlPresence(passive: false)))
        }
        startReadLoop(stream: confirmed.inbound, connectionId: connectionId)
        startHeartbeat(connectionId: connectionId)
        persistLastTarget(target)
        if let server = ServerRegistry.shared.activeServer { prefetchOfferedEndpoints(for: server) }
    }

    /// The TV that playback was just followed to did not last: the one before
    /// is in control again, and is the one to reconnect to.
    private func goBackIfJustFollowed() {
        guard let from = followedFrom, .now < from.until else { return }
        Self.logger.info("control: the TV that was followed is gone; going back")
        activeTarget = from.target
        lastTarget = from.target
        state = nil
        clearPendingLaunch()
        if from.target.targetsActiveServer { persistLastTarget(from.target) } else { forgetPersistedTarget() }
    }

    /// Connects to the Roku a scanned pairing link names, first keeping its
    /// pairing key, or dropping the old one when the link says `plain`. The
    /// remote opens to show how it went.
    func connect(pairingLink link: SiloControlPairingLink) async {
        if let key = link.key {
            pairingKeys.store(key, forTV: link.deviceId)
        } else {
            pairingKeys.forget(tv: link.deviceId)
        }
        isShowingRemoteControl = true
        await connect(to: link.target)
    }

    /// What the phone says when a Roku doesn't answer: the phone can't open
    /// Silo there (Roku forbids phone apps its control protocol), so the
    /// viewer has to.
    nonisolated static func unreachableMessage(for target: SiloControlTarget) -> String {
        target.transport.isRoku
            ? AppLanguage.string(.remoteErrorUnreachableRoku(target.name))
            : AppLanguage.string(.remoteErrorUnreachable(target.pickerTitle))
    }

    nonisolated static func pairingNeededMessage(for target: SiloControlTarget) -> String {
        AppLanguage.string(.remoteErrorRequiresPairing(target.name))
    }

    /// The last controlled TV when it was a Roku, for the TV picker to say
    /// how to bring it back.
    static var rememberedRoku: (id: String, name: String)? {
        guard let persisted = loadPersistedTarget(), persisted.transport?.isRoku == true else { return nil }
        return (persisted.id, persisted.name)
    }

    func play(on target: SiloControlTarget, request: SiloControlPlaybackRequest) async {
        await play(on: target, request: request, presentRemote: true)
    }

    /// Starts connecting (if needed) and launching `request` on `target`,
    /// seeding `pendingLaunch` synchronously so the remote opens with the
    /// incoming item's artwork and animated feedback right away.
    func play(
        on target: SiloControlTarget,
        request: SiloControlPlaybackRequest,
        presentRemote: Bool
    ) async {
        await play(.title(request), on: target, presentRemote: presentRemote)
    }

    private func play(_ play: SiloControlPlay, on target: SiloControlTarget, presentRemote: Bool) async {
        // Reject a concurrent play before mutating pendingLaunch so an unsent
        // request can never leave the remote showing a title that wasn't sent.
        guard !launchInFlight, !playAttemptInFlight else { return }
        let pick = SiloControlPick(scope: .current, tvId: target.id, endedSessions: userEndedSessionCount,
                                   deadline: .now + Self.launchReconnectWait)
        playAttemptInFlight = true
        defer { playAttemptInFlight = false }

        let alreadyConnected = activeTarget?.id == target.id && session != nil
        let isSwitching = alreadyConnected && hasRemotePlayback
        let launchId = beginPendingLaunch(
            contentId: play.contentId,
            channel: play.channel,
            isSwitching: isSwitching,
            replacingContentId: isSwitching ? state?.contentId : nil,
            phase: alreadyConnected ? .preparing : .connecting
        )
        if activeTarget == nil {
            activeTarget = target
        }
        lastTarget = target
        if presentRemote {
            isShowingRemoteControl = true
        }
        guard await connect(to: target, allowCrossServer: true) else {
            clearPendingLaunch(matching: launchId)
            return
        }
        if let channel = play.channel {
            let isSupported = await channelSupport(for: pick)
            guard isSupported == true else {
                clearPendingLaunch(matching: launchId)
                // One that left has said so itself.
                if isSupported == false { errorMessage = AppLanguage.string(.castPickerUpdateTv) }
                return
            }
            if tuneRooms(to: channel) { return }
        }
        await launch(
            play,
            scope: pick.scope,
            replaceConsent: nil,
            presentRemote: presentRemote,
            pendingLaunchId: launchId
        )
    }

    /// Fire-and-forget entry point for sheets (like the TV picker) that want
    /// to dismiss immediately while connect + handoff run in parallel.
    func startPlay(
        on target: SiloControlTarget,
        request: SiloControlPlaybackRequest,
        presentRemote: Bool
    ) {
        Task { @MainActor [weak self] in
            await self?.play(on: target, request: request, presentRemote: presentRemote)
        }
    }

    /// The same for a channel, with the remote.
    func startPlay(on target: SiloControlTarget, channel: LiveTVChannel) {
        Task { @MainActor [weak self] in await self?.play(.channel(channel), on: target, presentRemote: true) }
    }

    func launch(
        _ request: SiloControlPlaybackRequest,
        replaceConsent: SiloControlReplaceConsent? = nil,
        presentRemote: Bool = true
    ) async {
        await launch(
            .title(request),
            scope: .current,
            replaceConsent: replaceConsent,
            presentRemote: presentRemote,
            pendingLaunchId: nil
        )
    }

    /// `scope` is whose play it is: the one that was active when they asked.
    private func launch(
        _ play: SiloControlPlay,
        scope: AccountScope?,
        replaceConsent: SiloControlReplaceConsent?,
        presentRemote: Bool,
        pendingLaunchId: UUID?
    ) async {
        // De-dup a double-tap before touching pendingLaunch: a second launch
        // while one is already in flight must neither send a duplicate `.launch`
        // nor clear the active launch's state.
        guard !launchInFlight else { return }
        if let pendingLaunchId, pendingLaunch?.id != pendingLaunchId { return }
        guard scope == .current else { return clearPendingLaunch(matching: pendingLaunchId) }
        viewerChoices += 1
        stoppedHere = nil
        guard let activeServer = ServerRegistry.shared.activeServer,
              let profileId = ServerRegistry.shared.activeProfileId,
              !profileId.isEmpty else {
            clearPendingLaunch(matching: pendingLaunchId)
            errorMessage = AppLanguage.string(.castRemoteErrorChooseServer)
            return
        }
        guard let session, activeTarget != nil else {
            clearPendingLaunch(matching: pendingLaunchId)
            errorMessage = AppLanguage.string(.remoteErrorChooseTvFirst)
            return
        }
        launchInFlight = true
        defer { launchInFlight = false }

        let launchId: UUID
        if let pendingLaunchId, pendingLaunch?.id == pendingLaunchId {
            pendingLaunch?.phase = .preparing
            launchId = pendingLaunchId
        } else if let existing = pendingLaunch, existing.contentId == play.contentId, existing.channel?.id == play.channel?.id {
            pendingLaunch?.phase = .preparing
            launchId = existing.id
        } else {
            let isSwitching = hasRemotePlayback
            launchId = beginPendingLaunch(
                contentId: play.contentId,
                channel: play.channel,
                isSwitching: isSwitching,
                replacingContentId: isSwitching ? state?.contentId : nil,
                phase: .preparing
            )
        }

        isConnecting = true
        errorMessage = nil
        pendingReplace = nil
        if presentRemote {
            isShowingRemoteControl = true
        }
        // Sending a title is engaging with the TV, even on a session that
        // attached silently; the TV hears it through `presence`.
        sessionIsAutoResumed = false

        let connectionId = self.connectionId
        let handshake = self.handshake
        let isRoku = activeTarget?.transport.isRoku == true
        do {
            let message: SiloControlMessage
            switch play {
            case .title(let request):
                let playback = isRoku
                    ? try await Self.rokuPlayback(request, ensureIdentity: {
                        try self.ensureActiveIdentity(scope, serverId: activeServer.id, profileId: profileId)
                    })
                    : request
                message = .launch(SiloControlLaunchRequest(serverId: activeServer.id, playback: playback))
            case .channel(let channel):
                let requestId = UUID().uuidString.lowercased()
                if pendingLaunch?.id == launchId { pendingLaunch?.channelRequestId = requestId }
                message = .launchChannel(SiloControlChannelLaunch(
                    serverId: activeServer.id, channelId: channel.id, requestId: requestId
                ))
            }
            guard self.connectionId == connectionId, pendingLaunch?.id == launchId else { return }
            // Display metadata must never delay a handoff.
            let profileName = CurrentProfileStore.shared.freshProfile
                .flatMap { $0.id == profileId ? $0.name : nil }
            let ready = try await prepareRemoteIdentity(
                launchId: launchId,
                scope: scope,
                server: activeServer,
                profileId: profileId,
                profileName: profileName,
                play: play,
                replaceConsent: replaceConsent,
                session: session,
                handshake: handshake
            )
            guard self.connectionId == connectionId, pendingLaunch?.id == launchId else { return }
            try ensureActiveIdentity(scope, serverId: activeServer.id, profileId: profileId)
            guard ServerRegistry.serverIdsMatch(ready.serverId, activeServer.id),
                  ready.profileId == profileId else {
                throw SiloControlHandoffError.invalidResponse
            }
            adoptEffectiveTarget(server: activeServer)
            if let channel = play.channel {
                // The TV is ready for it. Nothing before this says so, and a
                // channel that plays here goes on until then.
                let choices = viewerChoices
                stoppedHere = await stopChannelHere().map { ($0, for: channel) }
                guard self.connectionId == connectionId, pendingLaunch?.id == launchId else {
                    let hasLeft = self.connectionId != connectionId && viewerChoices == choices
                    // The TV never heard of it. Otherwise the viewer went on
                    // to something else.
                    if hasLeft { giveBackChannel() } else { stoppedHere = nil }
                    return
                }
                try ensureActiveIdentity(scope, serverId: activeServer.id, profileId: profileId)
            }
            if let calledOff, calledOff.requestId == pendingLaunch?.offerRequestId {
                throw SiloControlHandoffError.cancelled(calledOff.displayMessage)
            }
            if case .launchChannel(let request) = message {
                unansweredChannel = UnansweredChannel(requestId: request.requestId, offerId: pendingLaunch?.offerRequestId)
            }
            // Mark `.starting` before sending so an immediate state reply from
            // the TV on LAN is reconciled against the sent launch.
            pendingLaunch?.phase = .starting
            try await session.send(message)
            guard self.connectionId == connectionId else { return }
            isConnecting = false
            if let currentPending = pendingLaunch, currentPending.id == launchId {
                armPendingLaunchTimeout(for: currentPending)
            }
        } catch SiloControlHandoffError.replaceConfirmationRequired(let nowPlaying, let message) {
            // Nothing changed on the TV; the session stays up while the user
            // decides.
            guard self.connectionId == connectionId, pendingLaunch?.id == launchId else { return }
            isConnecting = false
            clearPendingLaunch(matching: launchId)
            pendingReplace = SiloControlPendingReplace(
                play: play, scope: scope, nowPlaying: nowPlaying,
                tvName: activeTarget?.pickerTitle, fallbackMessage: message
            )
        } catch SiloControlHandoffError.cancelled(let message)
                    where handshake.tvSupports(SiloControlFeature.multiController) {
            // A TV that keeps several controllers keeps this one too when it
            // turns a handoff down, e.g. because another device's play
            // superseded it. Report it; the session stays.
            guard self.connectionId == connectionId, pendingLaunch?.id == launchId else { return }
            isConnecting = false
            clearPendingLaunch(matching: launchId)
            reportCancellation(message)
        } catch {
            guard self.connectionId == connectionId, pendingLaunch?.id == launchId else { return }
            clearPendingLaunch(matching: launchId)
            giveBackChannel(reason: error.localizedDescription)
            fail(error.localizedDescription, connectionId: connectionId)
        }
    }

    /// `request` as a Roku reads it (`SiloControlRokuLaunch`). Only a
    /// subtitle pick needs the version's track list, from the cached detail
    /// or one read. `ensureIdentity` runs after the read and throws when the
    /// server or profile changed meanwhile, so the launch stops rather than
    /// map the subtitle with another scope's track list.
    static func rokuPlayback(
        _ request: SiloControlPlaybackRequest,
        fetchDetail: (String) async -> ItemDetail? = { try? await SiloAPI.shared.itemDetail(contentId: $0) },
        ensureIdentity: () throws -> Void
    ) async throws -> SiloControlPlaybackRequest {
        var version: FileVersion?
        if let fileId = request.fileId, let subtitle = request.subtitleTrackIndex, subtitle >= 0 {
            var detail: ItemDetail? = ResponseCache.shared.get(CacheKey.itemDetail(request.contentId))
            if detail == nil {
                detail = await fetchDetail(request.contentId)
                try ensureIdentity()
            }
            version = detail?.versions?.first { $0.fileId == fileId }
        }
        return SiloControlRokuLaunch.playback(request, version: version)
    }

    /// The user agreed to replace what the TV is playing.
    func confirmReplace() {
        guard let pending = pendingReplace else { return }
        pendingReplace = nil
        let consent = SiloControlReplaceConsent(contentId: pending.nowPlaying?.contentId)
        Task { await launch(pending.play, scope: pending.scope, replaceConsent: consent, presentRemote: true, pendingLaunchId: nil) }
    }

    func cancelReplace() {
        pendingReplace = nil
    }

    private func prepareRemoteIdentity(
        launchId: UUID,
        scope: AccountScope?,
        server: ServerEntry,
        profileId: String,
        profileName: String?,
        play: SiloControlPlay,
        replaceConsent: SiloControlReplaceConsent?,
        session: SiloControlSession,
        handshake: SiloControlHandshake
    ) async throws -> SiloControlHandoffReady {
        func requirePendingLaunch() throws {
            guard self.handshake === handshake, pendingLaunch?.id == launchId else { throw CancellationError() }
            try ensureActiveIdentity(scope, serverId: server.id, profileId: profileId)
        }

        // A TV the viewer did not pick gets nothing it could use elsewhere, and
        // only what it needs to answer that it is signed in already.
        let isFollowed = activeTarget?.isFollowed == true
        let tvId = isFollowed ? nil : activeTarget?.id
        let resumeToken = tvId.flatMap { resumeTokens.token(tvId: $0, serverId: server.id, profileId: profileId) }
        let preferFastOffer = activeTarget?.targetsActiveServer == true || resumeToken != nil
        // The deployment's other addresses let a TV that can't reach the
        // phone's URL still prepare the profile. Served from our warm cache
        // when fresh; otherwise bounded so a slow read never stalls launching
        // on a same-server or already-handed-off TV.
        async let endpointsFetch = isFollowed ? nil : offeredEndpoints(for: server, fast: preferFastOffer)
        let titleDetail: ItemDetail? = play.contentId.flatMap { ResponseCache.shared.get(CacheKey.itemDetail($0)) }
        guard let version = try await handshake.negotiatedVersion(within: Self.helloWait), version >= 2 else {
            throw SiloControlHandoffError.updateRequired
        }
        // The server-side approval runs under the owner captured here: the
        // same account, credential and profile the offer names.
        guard let auth = await TokenStore.shared.captureOrdinaryRequestAuth(), auth.accessToken != nil,
              ServerRegistry.serverIdsMatch(auth.account.serverId, server.id),
              auth.profileId == profileId else {
            throw SiloControlHandoffError.identityChanged
        }
        let identity = HTTPRequestIdentity(serverId: auth.account.serverId, serverURL: auth.account.serverURL,
            profileId: profileId, clientFamily: AppleDeviceIdentity.current.clientFamily)
        let api = SiloAPI.shared.apiV2Client

        let requestId = UUID().uuidString
        try requirePendingLaunch()
        handshake.beginHandoff(requestId: requestId)
        pendingLaunch?.offerRequestId = requestId
        defer { handshake.endHandoff() }

        let endpoints = await endpointsFetch
        let title = play.channel?.displayName ?? titleDetail.flatMap(SiloControlOfferTitle.make(for:))
            ?? pendingLaunch.flatMap { $0.contentId == play.contentId ? $0.title : nil }
        try requirePendingLaunch()
        try await session.send(.handoffOffer(SiloControlHandoffOffer(
            requestId: requestId,
            serverId: server.id,
            serverURL: server.url,
            serverName: isFollowed ? nil : server.displayName,
            profileId: profileId,
            profileName: isFollowed ? nil : profileName,
            title: isFollowed ? nil : title,
            serverIdentity: server.verifiedServerId,
            serverEndpoints: endpoints,
            resumeToken: resumeToken,
            replaceConfirmed: replaceConsent != nil ? true : nil,
            replacingContentId: replaceConsent?.contentId
        )))
        func remember(_ ready: SiloControlHandoffReady) {
            guard let tvId else { return }
            resumeTokens.store(ready.resumeToken, tvId: tvId, serverId: server.id, profileId: profileId)
        }

        // A TV that already holds this phone's profile answers `handoff_ready`
        // (reused) without a challenge.
        let challenge: SiloControlHandoffChallenge
        switch try await handshake.firstReply(to: requestId, within: Self.handoffReplyWait) {
        case .ready(let ready):
            try requirePendingLaunch()
            remember(ready)
            return ready
        case .challenge(let issued):
            guard !isFollowed else { throw SiloControlHandoffError.notPicked }
            challenge = issued
        }
        do {
            try requirePendingLaunch()

            let lookup = try await api.deviceLookup(code: challenge.userCode, identity: identity,
                expectedAccount: auth.account, expectedAuth: auth)
            guard Self.isRemotePlaybackHandoff(lookup, answering: challenge) else {
                throw SiloControlHandoffError.invalidResponse
            }

            try requirePendingLaunch()
            try await api.decideDeviceLogin(code: challenge.userCode, approveHandoff: true, identity: identity,
                expectedAccount: auth.account, expectedAuth: auth)

            try requirePendingLaunch()
            // Tell the TV immediately over LAN so it polls for tokens right
            // away instead of sleeping through a `pending` poll interval.
            if handshake.tvSupports(SiloControlFeature.handoffApproved) {
                session.enqueue(.handoffApproved(SiloControlHandoffApproved(requestId: requestId)))
            }

            let ready = try await handshake.ready(for: requestId, within: Self.handoffReplyWait)
            guard await TokenStore.shared.currentOrdinaryRequestAuth(matchingIdentityOf: auth) != nil else {
                throw SiloControlHandoffError.identityChanged
            }
            try requirePendingLaunch()
            remember(ready)
            return ready
        } catch {
            // Best effort: a deny that fails (or is refused because the owner
            // changed) leaves the request to expire on the server.
            try? await api.decideDeviceLogin(code: challenge.userCode, approveHandoff: false, identity: identity,
                expectedAccount: auth.account, expectedAuth: auth)
            throw error
        }
    }

    /// The TV's challenge is only approvable when the server describes the
    /// same request: its match code, opened for remote playback, and ending
    /// in a temporary session rather than a full sign-in.
    static func isRemotePlaybackHandoff(_ lookup: DeviceLookupResponse, answering challenge: SiloControlHandoffChallenge) -> Bool {
        lookup.matchCode == challenge.matchCode
            && lookup.clientPurpose == "remote_playback"
            && lookup.temporary == true
    }

    /// Warm the server's connections document in the background after
    /// connecting so the first launch doesn't pay an extra serial round-trip.
    private func prefetchOfferedEndpoints(for server: ServerEntry) {
        let key = Self.endpointsCacheKey(for: server)
        if let cached = offeredEndpointsCache,
           cached.key == key,
           Date().timeIntervalSince(cached.fetchedAt) < Self.offeredEndpointsTTL {
            return
        }
        offeredEndpointsPrefetchTask?.cancel()
        offeredEndpointsGeneration &+= 1
        let generation = offeredEndpointsGeneration
        offeredEndpointsPrefetchTask = Task { @MainActor [weak self] in
            let endpoints = await Self.fetchOfferedEndpoints(for: server)
            guard !Task.isCancelled,
                  let self,
                  self.offeredEndpointsGeneration == generation,
                  let endpoints,
                  ServerRegistry.shared.activeServer.map(Self.endpointsCacheKey(for:)) == key else { return }
            self.offeredEndpointsCache = CachedOfferedEndpoints(key: key, endpoints: endpoints, fetchedAt: Date())
        }
    }

    private func offeredEndpoints(for server: ServerEntry, fast: Bool) async -> [ServerEndpoint]? {
        guard server.verifiedServerId != nil else { return nil }
        let key = Self.endpointsCacheKey(for: server)
        if let cached = offeredEndpointsCache,
           cached.key == key,
           Date().timeIntervalSince(cached.fetchedAt) < Self.offeredEndpointsTTL {
            return cached.endpoints
        }
        offeredEndpointsGeneration &+= 1
        let generation = offeredEndpointsGeneration
        let wait = fast ? Self.sameServerEndpointsWait : Self.crossServerEndpointsWait
        return await withCheckedContinuation { continuation in
            let first = FirstResult<[ServerEndpoint]?>(continuation)
            let lookup = Task { @MainActor [weak self] in
                let endpoints = await Self.fetchOfferedEndpoints(for: server)
                if let self,
                   let endpoints,
                   self.offeredEndpointsGeneration == generation,
                   ServerRegistry.shared.activeServer.map(Self.endpointsCacheKey(for:)) == key {
                    self.offeredEndpointsCache = CachedOfferedEndpoints(key: key, endpoints: endpoints, fetchedAt: Date())
                }
                first.resume(endpoints)
            }
            Task {
                try? await Task.sleep(for: wait)
                first.resume(nil)
                _ = lookup
            }
        }
    }

    private static func endpointsCacheKey(for server: ServerEntry) -> String {
        "\(server.id)|\(server.url)|\(server.verifiedServerId ?? "")"
    }

    /// The addresses the server offers besides the phone's own, from its
    /// connections document. Empty (nil) when the server predates the
    /// contract, the phone has no identity for it, or the read fails.
    private static func fetchOfferedEndpoints(for server: ServerEntry) async -> [ServerEndpoint]? {
        guard server.verifiedServerId != nil,
              let token = await TokenStore.shared.getAccessToken(for: server.id), !token.isEmpty,
              let document = await ServerIdentityResolver().fetchConnections(
                  serverURL: server.url, bearer: token
              ),
              document.serverId == server.verifiedServerId else {
            return nil
        }
        let endpoints = document.usableEndpoints
        return endpoints.isEmpty ? nil : endpoints
    }

    private final class FirstResult<Value: Sendable>: Sendable {
        private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Value, Never>?>

        init(_ continuation: CheckedContinuation<Value, Never>) {
            self.continuation = OSAllocatedUnfairLock(initialState: continuation)
        }

        func resume(_ value: Value) {
            continuation.withLock { pending in
                pending?.resume(returning: value)
                pending = nil
            }
        }
    }

    @discardableResult
    private func beginPendingLaunch(
        contentId: String?,
        channel: LiveTVChannel? = nil,
        title: String? = nil,
        isSwitching: Bool,
        replacingContentId: String?,
        phase: SiloControlPendingLaunch.Phase
    ) -> UUID {
        pendingLaunchTimeoutTask?.cancel()
        pendingLaunchTimeoutTask = nil
        pendingLaunchMetadataTask?.cancel()
        pendingLaunchMetadataTask = nil

        var pending = SiloControlPendingLaunch(
            contentId: contentId,
            title: title,
            isSwitching: isSwitching,
            replacingContentId: replacingContentId,
            phase: phase
        )
        pending.replacingSessionId = state?.sessionId
        pending.followsSentLaunch = pendingLaunch.map { $0.phase == .starting || $0.followsSentLaunch } ?? false
        if let channel {
            pending.channel = channel
            pending.title = channel.name
            pending.subtitle = channel.displayName
        }
        var needsAsyncMetadata = false
        if let contentId, !contentId.isEmpty {
            if let cached: ItemDetail = ResponseCache.shared.get(CacheKey.itemDetail(contentId)) {
                let cachedSeries: ItemDetail? = cached.seriesId.flatMap {
                    ResponseCache.shared.get(CacheKey.itemDetail($0))
                }
                pending.apply(.from(
                    cached,
                    seriesPosterURL: cachedSeries?.posterUrl,
                    seriesBackdropURL: cachedSeries?.backdropUrl
                ))
            } else {
                needsAsyncMetadata = true
            }
        }
        pendingLaunch = pending
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        if needsAsyncMetadata, let contentId {
            let launchId = pending.id
            let capturedServerId = ServerRegistry.shared.activeServer?.id
            let capturedAccountId = AuthService.shared.accountID
            let capturedOwner = TokenStore.shared.ownerSnapshot
            let capturedCacheToken = ResponseCache.shared.writeToken
            let detailKey = CacheKey.itemDetail(contentId)
            pendingLaunchMetadataTask = Task { @MainActor [weak self] in
                guard let detail = try? await SiloAPI.shared.itemDetail(contentId: contentId),
                      !Task.isCancelled,
                      let self,
                      self.pendingLaunch?.id == launchId,
                      self.pendingLaunch?.contentId == contentId,
                      ServerRegistry.shared.activeServer?.id == capturedServerId,
                      AuthService.shared.accountID == capturedAccountId,
                      TokenStore.shared.ownerSnapshot == capturedOwner,
                      !ResponseCache.shared.wasInvalidated(detailKey, after: capturedCacheToken) else { return }
                let cachedSeries: ItemDetail? = detail.seriesId.flatMap {
                    ResponseCache.shared.get(CacheKey.itemDetail($0))
                }
                self.pendingLaunch?.apply(.from(
                    detail,
                    seriesPosterURL: cachedSeries?.posterUrl,
                    seriesBackdropURL: cachedSeries?.backdropUrl
                ))
            }
        }
        return pending.id
    }

    private func armPendingLaunchTimeout(for pending: SiloControlPendingLaunch) {
        pendingLaunchTimeoutTask?.cancel()
        let launchId = pending.id
        let isSameItemReload = pending.contentId != nil && pending.contentId == pending.replacingContentId
        pendingLaunchTimeoutTask = Task { @MainActor [weak self] in
            if isSameItemReload {
                try? await Task.sleep(for: Self.sameItemReloadSettle)
                guard !Task.isCancelled, let self,
                      let current = self.pendingLaunch, current.id == launchId else { return }
                // If an older TV never emitted a loading tick for a same-item
                // restart but is actively playing the item, settle cleanly.
                if !current.hasSeenTargetLoading,
                   current.replacingSessionId == nil,
                   self.state?.contentId == current.contentId,
                   self.state?.isLoading == false {
                    self.clearPendingLaunch()
                    return
                }
                try? await Task.sleep(for: Self.launchStartTimeout - Self.sameItemReloadSettle)
            } else {
                try? await Task.sleep(for: pending.channel == nil ? Self.launchStartTimeout : Self.channelStartTimeout)
            }
            guard !Task.isCancelled, let self, self.pendingLaunch?.id == launchId else { return }
            self.clearPendingLaunch()
            guard pending.channel != nil else { return }
            self.unansweredChannel = nil
            self.giveBackChannel()
        }
    }

    private func clearPendingLaunch(matching launchId: UUID? = nil) {
        if let launchId, pendingLaunch?.id != launchId { return }
        pendingLaunchTimeoutTask?.cancel()
        pendingLaunchTimeoutTask = nil
        pendingLaunchMetadataTask?.cancel()
        pendingLaunchMetadataTask = nil
        pendingLaunch = nil
    }

    /// What `stopChannelHere` stopped plays here again, unless the viewer went
    /// on to something else.
    private func giveBackChannel(reason: String? = nil) {
        guard let (stopped, channel) = stoppedHere else { return }
        stoppedHere = nil
        guard stopped.scope == .current, !playsSomethingHere() else { return }
        let title = reason.map { LocalizedStringResource(String.LocalizationValue($0)) }
        resumeChannelHere(stopped, LiveTVMessage(title: title ?? .tvLiveSwitchFailed(AppLanguage.isolated(channel.displayName))))
        // It opened for a channel that the TV does not play.
        isShowingRemoteControl = false
    }

    /// Goes by itself: a TV that plays nothing sends no state that would clear
    /// it. Without a connection it stays, as all that there is to say.
    private func show(error message: String) {
        let until = ContinuousClock.now + .seconds(3)
        errorMessage = message
        errorUntil = until
        Task { [weak self] in
            try? await Task.sleep(until: until)
            if let self, errorUntil == until, errorMessage == message, state != nil { errorMessage = nil }
        }
    }

    /// The TV took the launch back. The remote says so, or the channel that
    /// plays here again does.
    private func reportCancellation(_ message: String) {
        giveBackChannel(reason: message)
        show(error: message)
    }

    private func ensureActiveIdentity(_ scope: AccountScope?, serverId: String, profileId: String) throws {
        guard AccountScope.current == scope, ServerRegistry.shared.activeServerId == serverId,
              ServerRegistry.shared.activeProfileId == profileId else {
            throw SiloControlHandoffError.identityChanged
        }
    }

    private func adoptEffectiveTarget(server: ServerEntry) {
        guard let target = activeTarget else { return }
        let effective = SiloControlTarget(
            id: target.id,
            name: target.name,
            endpoint: target.endpoint,
            serverId: server.id,
            serverName: server.displayName,
            protocolVersion: target.protocolVersion,
            isPlaying: true,
            serverIdentity: server.verifiedServerId,
            transport: target.transport,
            keyId: target.keyId,
            isFollowed: target.isFollowed
        )
        activeTarget = effective
        lastTarget = effective
        persistLastTarget(effective)
    }

    func send(_ command: SiloControlCommand) {
        if command.name == .setPlaybackSpeed && !supportsPlaybackSpeed { return }
        var command = command
        var launchId: UUID?
        if command.name == .contextAction {
            guard handshake.tvSupports(SiloControlFeature.contextActions), let id = command.value,
                  let action = state?.contextActions?.first(where: { $0.id == id }),
                  commands.consume(action: id) else { return }
            state?.contextActions?.removeAll { $0.id == id }
            if action.name == "play_next" { launchId = prepareNextEpisode() }
        } else if command.name == .playNext {
            launchId = prepareNextEpisode()
        }
        // The TV has moved on from the session in its last state.
        let endsOpening = command.name == .stop && unansweredChannel.map { .now < $0.deadline } == true
        if handshake.tvSupports(SiloControlFeature.commandReceipt) {
            commands.tag(&command, session: endsOpening ? nil : state?.sessionId, launchId: launchId)
        }
        if command.name == .stop {
            channelStep?.cancel()
            unansweredChannel = nil
            stoppedHere = nil
            let preparing = pendingLaunch.map { $0.phase != .starting } == true
            clearPendingLaunch()
            if let requestId = handshake.handoffRequestId {
                handshake.endHandoff()
                session?.enqueue(.handoffCancel(.init(requestId: requestId, reason: "cancelled", message: nil)))
            }
            if preparing {
                isConnecting = false
                // A cancelled connection with no mounted title has no
                // playback session a Stop can safely address.
                guard hasRemotePlayback || endsOpening else { return }
            }
        }
        // Any outbound command counts as user engagement — the session is no
        // longer a passive auto-resume attachment after this.
        sessionIsAutoResumed = false
        session?.enqueue(.control(command))
    }

    /// Sends the explicit command for what the remote shows, never the
    /// toggle: two people pressing at once must not cancel each other out.
    func togglePlayPauseOptimistic() {
        let wasPlaying = clock.isPlaying()
        clock.setOptimisticPlaying(!wasPlaying)
        send(wasPlaying ? .pause : .play)
    }

    func seekOptimistic(to seconds: Double) {
        // Every seek comes through here, the lock screen's too.
        let seconds = state?.channel?.clamped(seconds) ?? seconds
        clock.setOptimisticTime(seconds)
        send(.seek(seconds: seconds))
    }

    func playNext() {
        send(.playNext)
    }

    // MARK: Channels

    private func followChannel() {
        let id = pendingLaunch?.channel?.id ?? state?.channel?.id
        channelInfo.follow(id)
        LiveTVStore.shared.remoteStepsThroughLineup = id != nil
    }

    /// The channel after (1) or before (-1) the TV's in this phone's lineup.
    /// Nil for a channel that is not in it.
    func neighbour(_ step: Int) -> LiveTVChannel? {
        guard let id = pendingLaunch?.channel?.id ?? state?.channel?.id else { return nil }
        return LiveTVStore.shared.lineupNeighbour(of: id, step: step)
    }

    func stepChannel(_ step: Int) {
        if let next = neighbour(step), !tuneRooms(to: next) { changeChannel(to: next) }
    }

    /// Goes out once no other press follows. Internal for tests.
    func changeChannel(to next: LiveTVChannel) {
        guard hasActiveSession else { return }
        let launchId = beginPendingLaunch(
            contentId: nil, channel: next, isSwitching: true, replacingContentId: state?.contentId, phase: .preparing
        )
        channelStep?.cancel()
        stoppedHere = nil
        let scope = AccountScope.current
        channelStep = Task { [weak self] in
            try? await Task.sleep(for: Self.channelStepSettle)
            // The launch before it gives up on its next answer from the TV.
            while !Task.isCancelled, self?.launchInFlight == true { try? await Task.sleep(for: .milliseconds(50)) }
            guard !Task.isCancelled else { return }
            await self?.launch(.channel(next), scope: scope, replaceConsent: nil, presentRemote: false, pendingLaunchId: launchId)
        }
    }

    /// Rooms that play together change channel together. The server arranges
    /// that, and the remote shows the channel until it has.
    private func tuneRooms(to next: LiveTVChannel) -> Bool {
        let devices = SiloRemoteDevices.shared, continues = roomsLaunch != nil && roomsLaunch == pendingLaunch?.id
        guard devices.tuneRooms(playing: state?.sessionId, to: next, continues: continues) else { return false }
        let launchId = beginPendingLaunch(
            contentId: nil, channel: next, isSwitching: true, replacingContentId: state?.contentId, phase: .starting
        )
        roomsLaunch = launchId
        let change = devices.tuning?.id
        channelStep?.cancel()
        channelStep = Task { [weak self] in
            while !Task.isCancelled, devices.tuning?.id == change { try? await Task.sleep(for: .milliseconds(100)) }
            if !Task.isCancelled { self?.clearPendingLaunch(matching: launchId) }
        }
        return true
    }

    /// The TV's own text is English. These two are this app's.
    private static func text(of error: SiloControlErrorMessage) -> String {
        switch error.code {
        case SiloControlChannelError.unavailable: AppLanguage.string(.tvPlayerChannelGoneTitle)
        case SiloControlChannelError.streamLimit: AppLanguage.string(.tvLiveRefusedLimitTitle)
        default: error.message
        }
    }

    private func prepareNextEpisode() -> UUID? {
        if hasActiveSession {
            let id = beginPendingLaunch(
                contentId: nil,
                title: state?.nextEpisodeTitle,
                isSwitching: true,
                replacingContentId: state?.contentId,
                phase: .starting
            )
            if let currentPending = pendingLaunch {
                armPendingLaunchTimeout(for: currentPending)
            }
            return id
        }
        return nil
    }

    /// Shows the requested level immediately and holds it until the TV reports
    /// it — see ``RemoteVolumeReconciler`` for why absolute volume commands need
    /// that hold.
    func setVolume(_ v: Double) {
        guard pendingLaunch == nil, state != nil else { return }
        let clamped = min(max(v, 0), 1)
        volumeReconciler.requested(clamped)
        if var s = state {
            s.volume = clamped
            state = s
        }
        send(.setVolume(clamped))
    }

    func setMuted(_ m: Bool) {
        guard pendingLaunch == nil, state != nil else { return }
        // A held level describes an unmuted volume; an explicit mute supersedes it.
        volumeReconciler.clear()
        if var s = state {
            s.isMuted = m
            state = s
        }
        send(.setMuted(m))
    }

    /// Applies one hardware-button volume step.
    ///
    /// Steps always start from the retained `volume`, never from the zero the UI
    /// shows while muted: the TV keeps its level independently of mute, so
    /// sending `0` would overwrite it and leave a later unmute silent. A step
    /// down while muted is therefore a no-op — the TV is already silent, and the
    /// only thing a command could do there is destroy the stored level.
    func stepVolumeOptimistic(_ step: Int) {
        guard !volumeIsMuteOnly, let s = state, !(s.isMuted && step < 0) else { return }
        if s.isMuted { setMuted(false) }
        setVolume(s.volume + Double(step) / 16)
    }

    private func reconcileOptimisticVolume(
        _ next: SiloControlPlaybackState
    ) -> SiloControlPlaybackState {
        var reconciled = next
        reconciled.volume = volumeReconciler.reconcile(inbound: next.volume)
        return reconciled
    }

    func hideRemoteControl() {
        isShowingRemoteControl = false
    }

    func showRemoteControl() {
        guard hasActiveSession || isReconnecting || pendingLaunch != nil else { return }
        sessionIsAutoResumed = false
        isShowingRemoteControl = true
    }

    /// User-initiated disconnect: also forgets the persisted target so a
    /// future launch doesn't silently reattach to a TV the user let go of.
    func disconnect() {
        userEndedSessionCount += 1
        viewerChoices += 1
        forgetPersistedTarget()
        quietDisconnect()
    }

    /// User gave up on an in-flight reconnect: stop trying and forget the
    /// target so no later foreground probe silently reattaches to it.
    func cancelReconnect() {
        guard isReconnecting else { return }
        Self.logger.info("control: reconnect cancelled by user")
        userEndedSessionCount += 1
        forgetPersistedTarget()
        clearSession()
    }

    /// Tears the session down without touching the persisted target — used
    /// when *we* let go (idle auto-resumed session, failed probe), where a
    /// later foreground should still be allowed to resume.
    private func quietDisconnect() {
        clearSession(goodbye: true)
    }

    func appDidEnterBackground() {
        browser.stop()
        // A half-finished auto-resume probe can't complete while suspended;
        // let go quietly and let the next foreground re-probe.
        cancelAutoResumeProbe()
        if isAutoResuming {
            quietDisconnect()
        }
        guard session != nil else { return }
        wasBackgroundedWithActiveSession = true
        beginBackgroundRemoteControlGracePeriod()
    }

    func appDidBecomeActive() {
        endBackgroundRemoteControlGracePeriod()

        if let reason = pendingReconnectReason {
            // The session dropped while backgrounded; run the reconnect now
            // that sockets work again, with a fresh attempt budget.
            let display = pendingReconnectDisplay
            pendingReconnectReason = nil
            pendingReconnectDisplay = nil
            wasBackgroundedWithActiveSession = false
            beginReconnect(reason: reason, display: display)
            return
        }

        guard wasBackgroundedWithActiveSession else {
            attemptAutoResumeIfIdle()
            return
        }
        wasBackgroundedWithActiveSession = false

        if session == nil {
            beginReconnect(reason: Self.lostConnection)
        } else {
            session?.enqueue(.ping)
        }
    }

    /// Silently reattaches to the last-controlled TV when the app comes to
    /// the foreground (or launches) with no session, *if* that TV is
    /// currently playing per its Bonjour `playing` TXT flag. Idle TVs are
    /// never touched — a bare connection would flip them into the standby
    /// takeover screen.
    func attemptAutoResumeIfIdle() {
        guard session == nil,
              reconnectTask == nil,
              pendingReconnectReason == nil,
              !isReconnecting,
              autoResumeTask == nil,
              let persisted = Self.loadPersistedTarget(),
              ServerRegistry.serversMatch(
                  serverId: persisted.serverId,
                  verifiedServerId: persisted.serverIdentity,
                  serverId: ServerRegistry.shared.activeServerId,
                  verifiedServerId: ServerRegistry.shared.activeServer?.verifiedServerId
              )
        else { return }

        autoResumeGeneration += 1
        let generation = autoResumeGeneration
        autoResumeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.autoResumeGeneration == generation {
                    self.autoResumeTask = nil
                }
            }
            guard let browser = self?.browser,
                  var match = await browser.playingTarget(id: persisted.id, transport: persisted.transport, within: .seconds(4)),
                  let self, !Task.isCancelled, self.session == nil, self.autoResumeGeneration == generation else { return }

            Self.logger.info("control: auto-resume probe found playing TV")
            match.isFollowed = persisted.isFollowed == true
            self.isAutoResuming = true
            guard await self.connect(to: match, origin: .autoResume) else {
                self.isAutoResuming = false
                return
            }
            // Safety net: the TV sends state right after hello; if nothing
            // confirms playback shortly, let go quietly.
            try? await Task.sleep(for: .seconds(6))
            if self.isAutoResuming, self.autoResumeGeneration == generation {
                self.quietDisconnect()
            }
        }
    }

    private func cancelAutoResumeProbe() {
        autoResumeGeneration += 1
        autoResumeTask?.cancel()
        autoResumeTask = nil
    }

    private func startReadLoop(
        stream: AsyncThrowingStream<SiloControlMessage, Error>,
        connectionId: UUID
    ) {
        readTask?.cancel()
        // Inherits the main actor, so frames are handled without a hop.
        readTask = Task { [weak self] in
            do {
                for try await message in stream {
                    self?.handle(message, connectionId: connectionId)
                }
                guard let self, self.isLiveConnection(connectionId) else { return }
                self.beginReconnect(reason: Self.lostConnection)
            } catch {
                guard let self, self.isLiveConnection(connectionId) else { return }
                // The reason is logged, so English (D44); the screen shows
                // the error in the app's language if reconnecting fails.
                self.beginReconnect(
                    reason: AppLanguage.inEnglish { error.localizedDescription },
                    display: error.localizedDescription
                )
            }
        }
    }

    private func handle(_ message: SiloControlMessage, connectionId: UUID) {
        guard self.connectionId == connectionId else { return }
        // Liveness resets only on `.pong` (the TV's reply to our ping), not on
        // every inbound message — otherwise a half-open connection (our receive
        // path dead, send path alive) keeps the session pinned open. See the
        // matching note in TVControlReceiver.handle.
        switch message {
        case .hello(let hello):
            handshake.receive(message)
            volumeIsMuteOnly = hello.supports(SiloControlFeature.volumeMuteOnly)
            receiverSupportsSpeed = !hello.supports(SiloControlFeature.noPlaybackSpeed)
        case .handoffChallenge, .handoffReady:
            handshake.receive(message)
        case .handoffCancel(let cancel):
            handshake.receive(message)
            // Someone at the TV went back before the title or channel came up.
            if unansweredChannel?.offerId == cancel.requestId { unansweredChannel = nil }
            guard let pending = pendingLaunch, pending.offerRequestId == cancel.requestId else { return }
            if pending.phase == .starting {
                clearPendingLaunch()
                reportCancellation(cancel.displayMessage)
            } else {
                calledOff = cancel
            }
        case .commandReceipt(let receipt):
            guard handshake.tvSupports(SiloControlFeature.commandReceipt),
                  let command = commands.take(receipt.commandId, accepted: receipt.accepted),
                  !receipt.accepted else { return }
            let name = command.name
            clock.reject(name)
            if name == .setVolume, let confirmedVolume {
                volumeReconciler.clear()
                state?.volume = confirmedVolume.level
            } else if name == .setMuted, let confirmedVolume {
                state?.isMuted = confirmedVolume.muted
            }
            if let id = command.launchId { clearPendingLaunch(matching: id) }
            if command.action != nil { state?.contextActions = commands.availableActions }
            show(error: AppLanguage.string(.commonTryAgain))
        case .state(var inbound):
            if !handshake.tvSupports(SiloControlFeature.contextActions) { inbound.contextActions = nil }
            if handshake.tvSupports(SiloControlFeature.commandReceipt), !commands.accept(revision: inbound.revision) {
                return
            }
            confirmedVolume = (inbound.volume, inbound.isMuted)
            if state?.contentId != inbound.contentId || state?.sessionId != inbound.sessionId {
                volumeReconciler.clear()
                commands.resetPlayback()
            }
            inbound.contextActions = commands.reconcile(inbound.contextActions)
            let state = reconcileOptimisticVolume(inbound)
            self.state = state
            clock.ingest(state)
            updateNowPlaying(for: state)
            if let unansweredChannel, state.channel?.requestId == unansweredChannel.requestId, !state.isLoading || state.error != nil {
                self.unansweredChannel = nil
                // The TV says in an error frame that it did not take a channel.
                if state.error == nil { stoppedHere = nil }
            }
            if let pending = pendingLaunch {
                let nextPending = SiloControlLaunchTransition.reconcile(pending, with: state)
                if nextPending == nil {
                    clearPendingLaunch()
                } else {
                    pendingLaunch = nextPending
                }
            }
            isConnecting = false
            if errorUntil.map({ $0 <= .now }) ?? true { errorMessage = nil }
            let isIdle = state.isIdle
            if sessionIsAutoResumed, isIdle, !isShowingRemoteControl {
                // The user never engaged with this silently-resumed session.
                // Holding it open while the TV is idle would flip the TV into
                // the standby takeover screen — let go quietly instead.
                quietDisconnect()
                return
            }
            if isAutoResuming, !isIdle {
                isAutoResuming = false  // playback confirmed — reveal the mini-bar
            }
        case .error(let error):
            if isAutoResuming {
                quietDisconnect()
                return
            }
            // The launch that the TV called off had crossed that. Its answer
            // says nothing new.
            if isCancelledOnTV, ["handoff_required", "unauthorized"].contains(error.code) { return }
            // An older TV answers a command so, too. Every other code ends a
            // launch.
            let isAboutCommand = ["command_failed", "rate_limited"].contains(error.code)
            if !isAboutCommand { unansweredChannel = nil }
            // It is about the launch before, which the viewer has left for one
            // that is not on its way yet.
            if let pending = pendingLaunch, pending.phase != .starting, pending.followsSentLaunch { return }
            if !isAboutCommand || unansweredChannel == nil { clearPendingLaunch() }
            if !isAboutCommand { giveBackChannel(reason: Self.text(of: error)) }
            show(error: Self.text(of: error))
            isConnecting = false
        case .close(let reason):
            // The TV ended the session deliberately. An older TV only does
            // that for a takeover or Disconnect, so the phone forgets it and
            // never silently reattaches; a TV that keeps several controllers
            // says why (see `SiloControlClosePolicy`).
            Self.logger.info("control: received close from TV reason=\(reason ?? "none", privacy: .public)")
            if let followedFrom, .now < followedFrom.until {
                beginReconnect(reason: Self.lostConnection)
                return
            }
            switch SiloControlClosePolicy.response(
                reason: reason,
                tvKeepsOtherControllers: handshake.tvSupports(SiloControlFeature.multiController)
            ) {
            case .reconnect:
                beginReconnect(reason: Self.lostConnection)
            case .letGo(let forgetTarget):
                if forgetTarget { forgetPersistedTarget() }
                // A TV that keeps the target (full, refused, unused profile)
                // usually sent an error first: keep an open cover up to show
                // it, as a reconnect that gives up does.
                let keepCoverVisible = !forgetTarget && isShowingRemoteControl
                clearSession()
                isShowingRemoteControl = keepCoverVisible
            }
        case .ping:
            session?.enqueue(.pong)
        case .pong:
            missedHeartbeats = 0
        case .unsupported(let type):
            // A newer TV sent a message type this build predates.
            Self.logger.info("control: ignoring unsupported message type \(type, privacy: .public)")
        case .launch, .launchChannel, .control, .unsupportedControl, .handoffOffer, .handoffApproved, .presence:
            break
        }
    }

    private func startHeartbeat(connectionId: UUID) {
        heartbeatTask?.cancel()
        missedHeartbeats = 0
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.heartbeatInterval)
                guard let self, self.isLiveConnection(connectionId) else { return }
                self.missedHeartbeats += 1
                if self.missedHeartbeats > Self.maxMissedHeartbeats {
                    self.beginReconnect(reason: Self.lostConnection)
                    return
                }
                self.session?.enqueue(.ping)
            }
        }
    }

    /// True while `id` is the current connection and its hello has been sent,
    /// i.e. a drop now is a lost session rather than a failed connect.
    private func isLiveConnection(_ id: UUID) -> Bool {
        connectionId == id && isHandshakeComplete
    }

    /// `reason` is English: it is logged and compared. `display` is the text
    /// the remote shows if every attempt fails; nil shows `reason`.
    private func beginReconnect(reason: String, display: String? = nil) {
        goBackIfJustFollowed()
        guard let target = lastTarget else { clearSession(); return }
        // A reconnect attempt's own read loop / heartbeat reports the failed
        // connection through here too. Restarting would cancel the running
        // loop and hand it a fresh attempt budget — an endless
        // "Reconnecting…" while the TV is off. Let the loop see the failure.
        // `reconnectTask` is cleared when the loop finishes, so a stale
        // handle can't block a later drop (e.g. one deferred from the
        // background and resumed by `appDidBecomeActive`).
        if isReconnecting, reconnectTask != nil || pendingReconnectReason != nil {
            Self.logger.debug("control: reconnect already in progress; ignoring \(reason, privacy: .public)")
            return
        }
        Self.logger.info("control: beginReconnect reason=\(reason, privacy: .public) appState=\(UIApplication.shared.applicationState.rawValue, privacy: .public)")
        tearDown(.connection)
        isReconnecting = true
        errorMessage = nil

        // While backgrounded, sockets are suspended and every attempt would
        // fail — defer until the next foreground instead of burning the
        // attempt budget and wiping the session state.
        if UIApplication.shared.applicationState == .background {
            pendingReconnectReason = reason
            pendingReconnectDisplay = display
            return
        }
        pendingReconnectReason = nil
        pendingReconnectDisplay = nil

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for attempt in 1...Self.maxReconnectAttempts {
                if attempt > 1 {
                    try? await Task.sleep(for: .seconds(Double(attempt - 1)))   // backoff 1,2,3,4s
                }
                if Task.isCancelled { return }
                if await self.connect(to: target, origin: .reconnect), self.session != nil {
                    self.isReconnecting = false
                    self.reconnectTask = nil
                    return
                }
                if Task.isCancelled { return }
            }
            self.isReconnecting = false
            self.reconnectTask = nil
            Self.logger.info("control: reconnect gave up after \(Self.maxReconnectAttempts, privacy: .public) attempts")
            // Give up — but if the remote cover is open, keep it up showing
            // why (with "Choose a Different TV" as the recovery path) instead
            // of vanishing silently. The persisted target survives so a later
            // foreground can still silently resume if the TV comes back.
            let keepCoverVisible = self.isShowingRemoteControl
            self.clearSession()
            // A Roku that stops answering has usually left Silo, which only
            // the viewer can open again.
            // `reason` is English when the phone itself lost the TV (it is
            // compared and logged), so that one is shown from the catalog.
            if reason == Self.lostConnection {
                self.errorMessage = target.transport.isRoku
                    ? AppLanguage.string(.castRemoteErrorLostRoku(target.name))
                    : AppLanguage.string(.castRemoteErrorLostTv)
            } else {
                self.errorMessage = display ?? reason
            }
            self.isShowingRemoteControl = keepCoverVisible
        }
    }

    // MARK: - Teardown

    /// How much a teardown lets go of.
    private enum TeardownScope {
        /// The connection only. `beginReconnect` expects the same TV back,
        /// so the target, its last state, Now Playing and the background
        /// grace period stay for the reconnect UI.
        case connection
        /// The connection and everything tied to the session.
        case session
    }

    /// The one path that lets go of a connection: it stops the reader and
    /// heartbeat, fails any handshake wait on the connection at once, and
    /// closes the socket. `beginReconnect`, `fail`, `clearSession` and
    /// `connect` all start here and differ only in the client
    /// state they reset on top.
    ///
    /// With `goodbye`, the TV gets `.close` before the reader is cancelled:
    /// cancelling the stream consumer fires onTermination → connection
    /// teardown, which would race ahead of the `.close` and leave the TV
    /// seeing a bare EOF. (Same ordering as TVControlReceiver.closeActiveSession.)
    /// Returns the closing work so `connect` can await the goodbye.
    @discardableResult
    private func tearDown(_ scope: TeardownScope, goodbye: Bool = false) -> Task<Void, Never>? {
        let session = self.session
        let read = readTask
        // Invalidate the connection id first so anything the still-running
        // reader delivers during the goodbye is dropped by handle()'s guard.
        self.session = nil
        readTask = nil
        connectionId = nil
        isHandshakeComplete = false
        followedFrom = nil
        commands = SiloControlCommandTracker()
        errorUntil = nil
        confirmedVolume = nil
        volumeReconciler.clear()
        clock.reset()
        heartbeatTask?.cancel(); heartbeatTask = nil
        missedHeartbeats = 0
        handshake.close()
        // A channel on its way ends with the connection it was sent over. The
        // next one starts without it.
        channelStep?.cancel()
        unansweredChannel = nil
        stoppedHere = nil
        // One that waits for the next connection goes out over that.
        if let pending = pendingLaunch, pending.channel != nil, pending.phase != .connecting { clearPendingLaunch() }
        if scope == .session {
            detachNowPlaying()
            endBackgroundRemoteControlGracePeriod()
            wasBackgroundedWithActiveSession = false
        }
        if goodbye {
            guard session != nil || read != nil else { return nil }
            return Task {
                await session?.closeGracefully()
                read?.cancel()
            }
        }
        read?.cancel()
        guard let session else { return nil }
        return Task { await session.close() }
    }

    private func fail(_ message: String, connectionId: UUID?, quiet: Bool = false) {
        guard connectionId == nil || self.connectionId == connectionId else { return }
        if !quiet {
            errorMessage = message
            // Surface user-initiated failures in the remote cover. Reconnects
            // and auto-resume probes stay quiet so a failure the user didn't
            // start never takes over the screen.
            isShowingRemoteControl = true
        }
        // The session is gone: drop its last state so the cover shows the
        // error and "Choose a TV" instead of a frozen now-playing view. The
        // target stays; `clearSession` is the full reset.
        tearDown(.session)
        state = nil
        clearPendingLaunch()
        isConnecting = false
        isAutoResuming = false
        sessionIsAutoResumed = false
    }

    private func clearSession(goodbye: Bool = false) {
        tearDown(.session, goodbye: goodbye)
        reconnectTask?.cancel(); reconnectTask = nil
        cancelAutoResumeProbe()
        clearPendingLaunch()
        isReconnecting = false
        isAutoResuming = false
        sessionIsAutoResumed = false
        pendingReconnectReason = nil
        pendingReconnectDisplay = nil
        lastTarget = nil
        activeTarget = nil
        state = nil
        pendingReplace = nil
        isConnecting = false
        isShowingRemoteControl = false
    }

    private func beginBackgroundRemoteControlGracePeriod() {
        endBackgroundRemoteControlGracePeriod()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SiloControlRemote") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundRemoteControlGracePeriod()
            }
        }
    }

    private func endBackgroundRemoteControlGracePeriod() {
        guard backgroundTask != .invalid else { return }
        let task = backgroundTask
        backgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    // MARK: - Persisted target

    private func persistLastTarget(_ target: SiloControlTarget) {
        let value = PersistedControlTarget(
            id: target.id,
            name: target.name,
            serverId: target.serverId,
            serverName: target.serverName,
            serverIdentity: target.serverIdentity,
            transport: target.transport,
            isFollowed: target.isFollowed ? true : nil
        )
        guard let data = try? JSONEncoder().encode(value) else { return }
        UserDefaults.standard.set(data, forKey: Self.persistedTargetKey)
    }

    private static func loadPersistedTarget() -> PersistedControlTarget? {
        guard let data = UserDefaults.standard.data(forKey: persistedTargetKey) else { return nil }
        return try? JSONDecoder().decode(PersistedControlTarget.self, from: data)
    }

    private func forgetPersistedTarget() {
        UserDefaults.standard.removeObject(forKey: Self.persistedTargetKey)
    }

    private func makeHello(passive: Bool) -> SiloControlMessage {
        let device = AppleDeviceIdentity.current
        let server = ServerRegistry.shared.activeServer
        return .hello(SiloControlHello(
            role: .phone,
            deviceName: device.name,
            deviceId: device.id,
            serverId: server?.id,
            serverName: server?.displayName,
            supportedVersions: SiloControlProtocol.supportedVersions,
            serverIdentity: server?.verifiedServerId,
            features: SiloControlFeature.phoneFeatures,
            // A silent auto-resume never puts up the TV's standby screen.
            passive: passive ? true : nil
        ))
    }

    func updateNowPlaying(for state: SiloControlPlaybackState) {
        guard !state.isIdle else {
            detachNowPlaying()
            return
        }

        attachNowPlayingIfNeeded()
        if state.channel != nil {
            updateNowPlayingChannelArtwork(state.channel?.id)
        } else if let contentId = state.contentId {
            updateNowPlayingArtwork(contentId: contentId)
        }
        nowPlaying.update(
            title: state.title.isEmpty ? "Silo TV" : state.title, // i18n-ignore: product name on the lock screen
            duration: state.duration,
            position: clock.displayTime(),
            isPlaying: clock.isPlaying(),
            mediaKind: .video,
            artist: state.subtitle,
            albumTitle: activeTarget.map { AppLanguage.string(.castPlayingOn($0.pickerTitle)) },
            playbackRate: state.playbackSpeed
        )
    }

    private func attachNowPlayingIfNeeded() {
        let isLive = state?.channel != nil
        if isNowPlayingAttached, isNowPlayingLive != isLive { detachNowPlaying() }
        guard !isNowPlayingAttached else { return }
        isNowPlayingAttached = true
        isNowPlayingLive = isLive
        nowPlaying.attach(handlers: NowPlayingController.Handlers(
            play: { [weak self] in self?.send(.play) },
            pause: { [weak self] in self?.send(.pause) },
            canPause: { [weak self] in self?.state?.channel?.canPause != false },
            isPaused: { [weak self] in !(self?.clock.isPlaying() ?? false) },
            currentTime: { [weak self] in self?.clock.displayTime() ?? 0 },
            seek: { [weak self] seconds in self?.seekOptimistic(to: seconds) },
            stop: { [weak self] in self?.send(.stop) },
            next: { [weak self] in self?.playNext() },
            isNextEnabled: { [weak self] in self?.state?.hasNextEpisode == true },
            isLive: isLive,
            canSkip: { [weak self] in self?.state?.channel?.canSeek ?? true }
        ))
        if !isObservingSeekIntervals {
            isObservingSeekIntervals = true
            SeekIntervalPreferences.shared.observe(self) { [weak self] in
                self?.syncNowPlayingSkipIntervals()
            }
        }
        syncNowPlayingSkipIntervals()
    }

    private func syncNowPlayingSkipIntervals() {
        let pair = skipIntervals
        nowPlaying.setPreferredSkipIntervals(
            backward: Double(pair.backward),
            forward: Double(pair.forward)
        )
    }

    /// The phone may be reading about the next channel already, whose artwork
    /// does not go with the title of this one.
    private func updateNowPlayingChannelArtwork(_ channelId: String?) {
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkContentId = nil
        let info = channelInfo.item?.id == channelId ? channelInfo : nil
        nowPlaying.setArtworkURL((info?.picture ?? info?.poster ?? info?.item?.channel.logoUrl).flatMap(URL.init))
    }

    private func updateNowPlayingArtwork(contentId: String) {
        guard contentId != nowPlayingArtworkContentId else { return }
        nowPlayingArtworkContentId = contentId
        nowPlayingArtworkTask?.cancel()

        if let cached: ItemDetail = ResponseCache.shared.get(CacheKey.itemDetail(contentId)) {
            nowPlaying.setArtwork(from: cached)
            return
        }

        // Do not publish the previous cover while the new item's URL is unknown.
        nowPlaying.setArtworkURL(nil)
        nowPlayingArtworkTask = Task { [weak self] in
            guard !Task.isCancelled,
                  let detail = try? await SiloAPI.shared.itemDetail(contentId: contentId),
                  !Task.isCancelled else { return }
            self?.nowPlaying.setArtwork(from: detail)
        }
    }

    private func detachNowPlaying() {
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        nowPlayingArtworkContentId = nil
        isNowPlayingAttached = false
        nowPlaying.detach()
    }
}

/// Thrown by `SiloControlClient.withDeadline` when the operation outlives it.
struct SiloControlConnectTimeout: Error {}

extension SiloControlClient {
    /// Runs `operation` and throws `SiloControlConnectTimeout` if it hasn't
    /// finished within `deadline`. `onTimeout` runs before the throw and must
    /// unblock `operation` (e.g. close the connection it is waiting on): the
    /// group cannot return until both children finish, and a send parked in
    /// `NWConnection` doesn't observe task cancellation.
    static func withDeadline<T: Sendable>(
        _ deadline: Duration,
        onTimeout: @escaping @Sendable () async -> Void,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: deadline)
                await onTimeout()
                throw SiloControlConnectTimeout()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}
#endif
