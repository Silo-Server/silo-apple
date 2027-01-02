#if os(iOS) || os(tvOS)
import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

/// One channel on one screen. It stays the same from one program of a
/// scheduled channel to the next, and every change of channel makes another. A
/// remote's commands name it, so a late one never reaches the next channel.
struct LiveTVViewing: Equatable {
    var id = UUID().uuidString.lowercased()
    let channelID: String
    /// The remote's request that opened it.
    var requestID: String?
}

/// One player for the channel drawer, the full screen picture and, on iPhone
/// and iPad, the small one.
/// Only an explicit selection starts a session. Focus never calls the tuner.
@MainActor
@Observable
final class LiveTVStreamPlayer {
    enum Phase: Equatable { case idle, tuning, playing, reconnecting, failed }

    /// Shows playlists. `direct` shows a channel's own stream instead.
    let player: AVPlayer
    /// Keep the decoder's display layer through fullscreen, guide and
    /// Picture in Picture changes.
    @ObservationIgnored lazy var videoLayer = AVPlayerLayer(player: player)
    private let audioClaim: AetherAudioSessionOwnership.Claim
    /// Also between two channels, so that no other app's sound comes back there.
    private final class AudioHold { var isOn = false }
    private let audioHold = AudioHold()
    private var livePhase = Phase.idle
    private(set) var channel: LiveTVChannel?
    /// Set for as long as ``channel`` is.
    private(set) var viewing: LiveTVViewing?
    /// Those before it, by channel. A refused change goes back to one of them.
    @ObservationIgnored private var earlierViewings: [String: LiveTVViewing] = [:]
    /// The last change that was refused, and why.
    private(set) var refusedViewing: (viewing: LiveTVViewing, trouble: LiveTVTrouble)?
    private(set) var recent: [LiveTVChannel] = []
    /// The channel before this one. A live channel is in ``recent`` as soon as it plays.
    var previousChannel: LiveTVChannel? {
        let before = recent.first { $0.id != channel?.id }
        #if os(tvOS)
        // After a restart only the saved ones know.
        return before ?? rows.recent.first?.channel
        #else
        return before
        #endif
    }
    #if os(tvOS)
    /// The channels under the player's buttons.
    let rows = LiveTVPlayerRows()
    /// Pauses a live channel. A scheduled one has its player's own.
    @ObservationIgnored private lazy var liveSleepTimer: SleepTimer = {
        let timer = SleepTimer()
        timer.configure { [weak self] in self?.pauseHere(true) }
        return timer
    }()
    var sleepTimer: SleepTimer { scheduled?.model.sleepTimer ?? liveSleepTimer }

    /// A timer the viewer set goes on over a change between the two players.
    private func keepSleepTimer(_ seconds: Int) {
        if seconds > 0 { sleepTimer.start(seconds: seconds) }
    }

    /// What a phone set for a live channel. A scheduled one has its player's own.
    private(set) var remoteVolume = 1.0 { didSet { applyVolume() } }
    private(set) var remoteMuted = false { didSet { applyVolume() } }

    func setRemoteVolume(_ volume: Double) {
        remoteVolume = min(max(volume, 0), 1)
        if remoteVolume > 0 { remoteMuted = false }
    }

    func setRemoteMuted(_ muted: Bool) { remoteMuted = muted }

    private func applyVolume() {
        let gain = remoteMuted ? 0 : Float(remoteVolume)
        player.volume = gain
        direct?.setVolume(gain)
    }

    func applyVideoGravity() {
        let gravity = PlayerSettings.shared.videoGravity
        direct?.fit(gravity)
        videoLayer.videoGravity = gravity.avGravity
    }
    #endif
    private var livePaused = false
    private var liveStatus: LiveTVMessage?
    private(set) var hasCaptions = false
    #if os(tvOS)
    private(set) var audioTracks: [LiveTVAudioTrack] = []
    #endif
    /// What shows the channel's own stream while it is on.
    private(set) var direct: (any LiveTVDirectPicture)?
    /// Kept between channels: a new one takes longer to make.
    @ObservationIgnored private var directPicture: (any LiveTVDirectPicture)?
    private let makeDirect: @MainActor () throws -> any LiveTVDirectPicture
    #if os(tvOS)
    @ObservationIgnored private let display = ChannelDisplay()
    /// What the TV was last asked for. Nil is what it is set to.
    private struct ScreenMode: Equatable {
        var range: String?
        var rate: Double?
    }
    @ObservationIgnored private var screenMode = ScreenMode()
    #endif
    private(set) var showsDirectCaptions = false
    /// What a live channel can be rewound through; nil for one with no
    /// rewind. It moves every second, so only a time line reads it.
    private(set) var rewind: LiveTVRewind?
    /// Where the picture is has been read since the last seek of a live channel.
    var isMeasured: Bool { scheduled != nil || measured }
    @ObservationIgnored private var measured = true
    private var liveCanSeek = false
    private var liveBehindLive = false
    #if os(tvOS)
    // A phone title uses the root player cover. Wait for the guide's
    // cover dismissal and the old server slot to finish independently.
    private(set) var coverPresented = false
    private var pendingRetirements = 0
    var blocksLibraryPlayer: Bool { coverPresented || pendingRetirements > 0 }
    /// This channel's own player is up, and not one that still leaves.
    var isOnScreen: Bool { coverPresented && !coverCloses }
    /// The player of a channel that ended is still on its way out.
    private var coverCloses = false
    @ObservationIgnored private var coverTimer: LiveTVTimer?
    /// Far longer than it takes. A page that left can't say that its player
    /// closed, which would keep the next one and a film away.
    static let coverLimit: TimeInterval = 5

    /// A channel is on only in the full screen player. Closing that for the
    /// guide ends the channel. SwiftUI can also say false around the end of a
    /// closing, when the next channel is on already. Only a player on screen
    /// that isn't closing can end one, and the next waits for its own.
    var expanded: Bool {
        get { channel != nil && !coverCloses }
        set { if !newValue, isOnScreen { stop() } }
    }

    func coverAppeared() {
        coverPresented = true
        if channel == nil { closeCover() }
    }

    func coverDismissed() {
        coverTimer?.cancel()
        coverTimer = nil
        coverPresented = false
        coverCloses = false
    }

    private func closeCover() {
        coverCloses = true
        coverTimer?.cancel()
        coverTimer = scheduler.schedule(after: Self.coverLimit) { [weak self] in self?.coverDismissed() }
    }

    /// The channel that was on before the last stop, for the way back to it.
    private(set) var lastChannel: LiveTVChannel?
    /// What the channel list was narrowed to. It stays until the player closes.
    @ObservationIgnored var listChoice: LiveTVListChoice?
    #else
    var expanded = false
    /// The full player is on screen.
    var coverPresented = false
    /// In the full player, the small one or the system's window. The full one
    /// cannot come up over a page that covers the app.
    var isOnScreen: Bool { channel != nil && (coverPresented || !expanded || PictureInPictureCoordinator.shared.isEngaged) }
    @ObservationIgnored private let system = LiveTVSystemPlayback()
    /// The app is away, and the channel's stream was given back meanwhile.
    private var isAway = false
    /// Nothing but the phone itself would be heard now.
    @ObservationIgnored var isOnSpeaker: () -> Bool = {
        AVAudioSession.sharedInstance().currentRoute.outputs.allSatisfy { [.builtInSpeaker, .builtInReceiver].contains($0.portType) }
    }
    /// The channel was heard over headphones, a car or another speaker, and
    /// must not go on from the phone's own by itself.
    @ObservationIgnored private var wasElsewhere = false
    private var hasMovedToSpeaker: Bool { wasElsewhere && isOnSpeaker() }
    /// When headphones that were taken off paused the channel.
    @ObservationIgnored private var outputLostAt: Date?
    /// After a call, until the headphones are back.
    @ObservationIgnored private var outputReturn: LiveTVTimer?
    @ObservationIgnored private var receiverCheck: LiveTVTimer?
    @ObservationIgnored private var wasPlaying = false
    /// Time without playback, outside the app, is time away from the profile.
    @ObservationIgnored var notePlayback: (Bool) -> Void = { ProfileLaunchPreferences.shared.noteChannelPlayback(isPlaying: $0) }
    #endif
    /// Said over a playing picture for a moment.
    var notice: LiveTVMessage? {
        didSet {
            noticeTimer?.cancel()
            noticeTimer = nil
            timeNotice()
        }
    }
    private var noticeTimer: LiveTVTimer?

    /// The moment begins once there is a picture to say it over, or none will come.
    private func timeNotice() {
        guard notice != nil, noticeTimer == nil else { return }
        let current = withObservationTracking { phase } onChange: { [weak self] in
            Task { @MainActor in self?.timeNotice() }
        }
        guard current == .playing || current == .failed else { return }
        noticeTimer = scheduler.schedule(after: 8) { [weak self] in self?.notice = nil }
    }

    /// One library player follows a virtual channel across program boundaries.
    /// Its lifetime belongs to the tune, including while the guide is visible.
    struct Scheduled {
        let model: PlayerViewModel
        let session: LiveChannelSession
    }
    private(set) var scheduled: Scheduled?

    var phase: Phase {
        if let scheduled {
            switch scheduled.session.phase.displayed(showsPicture: scheduled.model.showsChannelPicture) {
            case .playing:
                return scheduled.model.isWaitingToPlay ? .reconnecting : .playing
            case .tuning: return .tuning
            case .unreachable: return .reconnecting
            case .nothingPlaying, .channelGone, .startFailed: return .failed
            }
        }
        return livePhase
    }

    /// What stands in the picture's place; nil while it plays.
    var status: LiveTVMessage? {
        guard let scheduled else { return liveStatus }
        return scheduled.session.phase.displayed(showsPicture: scheduled.model.showsChannelPicture).message
            ?? (scheduled.model.isWaitingToPlay ? .reconnecting : nil)
    }

    var paused: Bool {
        // Between two programs the file has ended or the next one loads;
        // nobody paused it.
        if let scheduled {
            return scheduled.model.liveChannelWaitsForPlay
                || (phase == .playing && !scheduled.model.offersPause && !scheduled.model.isLoading)
        }
        return livePaused
    }

    /// Something plays right now. At the end of a file nothing does, though
    /// nobody paused it. The time away from the profile goes by this.
    var isPlaying: Bool {
        phase == .playing && !paused && scheduled.map { $0.model.isPlaying || $0.model.isLoading } != false
    }

    /// Nothing rewinds while other rooms play along.
    var canSeek: Bool {
        if isShared { return false }
        if scheduled != nil { return phase == .playing }
        return liveCanSeek
    }

    /// Without rewind, Pause is only offered for every room at once.
    var offersPause: Bool { canSeek || isShared }

    /// Other rooms play the channel too. Each stays at its own live point.
    private(set) var isShared = false
    /// Takes Play and Pause for all of them.
    @ObservationIgnored private var sendToRooms: ((_ plays: Bool) -> Void)?
    /// This Play or Pause is not for the other rooms, or came from them.
    @ObservationIgnored private var appliesForRooms = false

    /// Nil once this screen plays by itself.
    func share(_ send: ((_ plays: Bool) -> Void)?) {
        sendToRooms = send
        guard isShared != (send != nil) else { return shareScheduled() }
        isShared = send != nil
        shareScheduled()
        // The system's controls lose their skips, or have them again.
        refresh()
    }

    private func shareScheduled() {
        guard let model = scheduled?.model else { return }
        model.channelPlaysInRooms = isShared
        model.sendGroupTransport = { [weak self] action, _ in self?.handToRooms(plays: action == "play") ?? false }
    }

    private func handToRooms(plays: Bool) -> Bool {
        guard isShared, !appliesForRooms, let sendToRooms else { return false }
        sendToRooms(plays)
        return true
    }

    /// Play or Pause for every room, or a remote's for this screen alone. In
    /// several rooms Play is at the live point.
    func apply(plays: Bool) {
        if plays, isShared { catchUp() } else { pauseHere(!plays) }
    }

    /// What happens in `body` is for this screen alone.
    private func onlyHere(_ body: () -> Void) {
        let outer = appliesForRooms
        appliesForRooms = true
        body()
        appliesForRooms = outer
    }

    var behindLive: Bool {
        if let scheduled { return paused || liveChannelIsBehind(scheduled.model) }
        return livePaused || liveBehindLive
    }

    let live: LiveTVStreamController
    private let scheduler: LiveTVScheduler
    private var lineupRevision: String?
    private var generation = 0
    /// Everything that still closes: players, sessions and unanswered starts.
    private var operation: Task<Void, Never>?
    /// The part of it a new channel waits for, so that one viewer does not
    /// hold two streams. It does not wait for a start nobody wants any more.
    private var closing: Task<Void, Never>?
    /// The part of it another login or a film waits for.
    private var retirement: Task<Void, Never>?
    /// A server that does not answer must not hold those up.
    static let retirementLimit: TimeInterval = 2
    private var profileSwitches = 0
    private weak var store: LiveTVStore?
    /// Events and the clock are followed while a channel is on, on any tab.
    private var followsStore = false
    private var load: LiveTVStreamController.Load?
    /// This load has shown a picture.
    private(set) var loadPlayed = false { didSet { loadShown = loadPlayed } }
    /// The same, or it came up paused on its first picture.
    private(set) var loadShown = false
    /// Since when it waits for more. A stall of a moment is left to the player.
    private var stalledSince: Date?
    private static let stallGrace: TimeInterval = 2
    /// The item has said that it cannot go on.
    private var hasFailed: Bool { stalledSince == .distantPast }
    private var pictureStands: Bool {
        if livePaused { return true }
        return loadPlayed && stalledSince.map { scheduler.now.timeIntervalSince($0) < Self.stallGrace } ?? true
    }
    /// The picture has run by itself, so that the next stop is a stall.
    private var isFlowing = false
    /// The viewer's last Play or seek. The player may wait after either.
    private var askedAt: Date?
    /// Where the player is in the stream, and what the stream can be rewound through.
    @ObservationIgnored var timeline: (AVPlayerItem) -> (position: Double, seekable: ClosedRange<Double>)? = {
        guard let range = $0.seekableTimeRanges.last?.timeRangeValue,
              range.start.isNumeric, range.end.isNumeric, $0.currentTime().isNumeric else { return nil }
        return ($0.currentTime().seconds, range.start.seconds...range.end.seconds)
    }
    /// Where the stream was, and when, before the viewer paused or rewound, or
    /// the picture ran dry. It would have gone on from there at one second a second.
    private var undisturbed: (at: Date, position: Double)?
    private var isMoved = false
    /// Where what this device keeps of the load began.
    private var keptFrom: Double?
    /// Tells a seek that a later one overtook.
    private var seeks = 0
    /// `rewind` is from the moment `placed`: the pause, or a later rewind in it.
    private var pause: (at: Date, rewind: LiveTVRewind?, placed: Date)?
    /// When Play ended a pause, and how long that was. The buffer can play on
    /// for a minute before a stream that was lost in the pause is found gone.
    private var resumed: (at: Date, after: TimeInterval)?
    private static let lostInPause: TimeInterval = 2 * 60
    /// When the player was found paused though nobody had pressed Pause here:
    /// unplugged headphones, the small window, or a failure about to be told.
    private var foundPausedAt: Date?
    /// A call or another app took the sound while the channel played. The end
    /// of that resumes it, and nothing else but the viewer does.
    private var isInterrupted = false
    private var watch: LiveTVTimer?
    private(set) var lastItem: AVPlayerItem?
    @ObservationIgnored private let speedTests: BandwidthProbeScheduler
    private enum ConnectionUse { case none, quiet, loading }
    @ObservationIgnored private var connectionUse = ConnectionUse.none
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?

    init(
        scheduler: LiveTVScheduler? = nil,
        player: AVPlayer = AVPlayer(),
        speedTests: BandwidthProbeScheduler? = nil,
        connect: @escaping @MainActor () async throws -> LiveTVStreamService = { try await .connect() },
        makeDirect: @escaping @MainActor () throws -> any LiveTVDirectPicture = { try LiveTVEnginePicture() }
    ) {
        self.scheduler = scheduler ?? LiveTVSystemScheduler.shared
        self.player = player
        self.speedTests = speedTests ?? .shared
        self.makeDirect = makeDirect
        live = LiveTVStreamController(scheduler: self.scheduler, connect: connect)
        // Even a paused stream owns its audio route. Removing the item on
        // retirement lets the last remaining owner release the shared session.
        audioClaim = AetherAudioSessionOwnership.Claim(isHoldingAudio: { [weak player, audioHold] in
            audioHold.isOn || player?.currentItem != nil
        })
        live.onChange = { [weak self] in self?.liveChanged() }
        live.onRefusedChange = { [weak self] in self?.notice = $0 }
        live.onReturnToScheduled = { [weak self] in
            guard let self else { return }
            noteRefusedViewing()
            begin($0, store: store ?? .shared, returns: true)
        }
        #if os(iOS)
        // Sound goes on when the phone is locked or shows another app.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        observePlaying()
        observeSoundOutput()
        #endif
        observeStreamEnd()
        observeNetwork()
        observeConnectionUse()
    }

    /// Speed tests wait while a channel opens or plays, as they do for films:
    /// one would take the bandwidth the picture needs. A paused channel does
    /// not hold them off.
    private func observeConnectionUse() {
        let use: ConnectionUse = withObservationTracking {
            guard channel != nil else { return .none }
            if paused || phase == .idle || phase == .failed { return .quiet }
            // While the server gives no answer for the channel, nothing loads,
            // and that can last as long as the channel is left on.
            return scheduled?.session.phase == .unreachable ? .quiet : .loading
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeConnectionUse() }
        }
        guard use != connectionUse else { return }
        connectionUse = use
        if use == .none {
            speedTests.playbackEnded(by: self)
        } else {
            speedTests.videoPlayer(self, isActive: use == .loading)
        }
    }

    /// A live playlist has an end only when the server closed it. Heard here,
    /// not in a view, which can be away when it happens.
    private func observeStreamEnd() {
        for name in [AVPlayerItem.failedToPlayToEndTimeNotification, AVPlayerItem.didPlayToEndTimeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let item = note.object as? AVPlayerItem
                MainActor.assumeIsolated { self?.playbackFailed(item) }
            }
        }
    }

    /// Whatever waits for the server is tried at once when the network returns.
    private func observeNetwork() {
        withObservationTracking {
            _ = ConnectionMonitor.shared.isServerReachable
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if ConnectionMonitor.shared.isServerReachable { self.hurry() }
                self.observeNetwork()
            }
        }
    }

    private func hurry(reverify: Bool = false) {
        live.hurry()
        if let scheduled, reverify || phase != .playing { scheduled.session.verify() }
    }

    /// The channel that channel up and down count from.
    var stepOrigin: LiveTVChannel? { live.stepOrigin ?? channel }

    /// `requestID` names a remote's request, and `viewingID` is the viewing the
    /// server asked for. The channel opens once `cleanup`, the end of what
    /// played in another player, is done. False when it is not taken now.
    @discardableResult
    func tune(
        _ next: LiveTVChannel, store: LiveTVStore? = nil, requestID: String? = nil, viewingID: String? = nil,
        after cleanup: Task<Void, Never>? = nil
    ) -> Bool {
        // A late retry or picker action can arrive as the room takes over.
        guard profileSwitches == 0, !WatchPartySession.shared.isEngaged else { return false }
        #if os(iOS)
        expanded = true
        #endif
        let hasNothingOn = if case .nothingPlaying = scheduled?.session.phase { true } else { false }
        if !isHolding, channel?.id == next.id, channel?.isLive == next.isLive,
           phase != .failed || (requestID != nil && hasNothingOn) {
            // A remote asks for it again to have it live, whatever it was doing.
            if let requestID {
                viewing?.requestID = requestID
                goLiveAndPlay()
            }
            if let viewingID { viewing?.id = viewingID }
            return true
        }
        if let cleanup {
            let earlier = closing
            closing = Task {
                await earlier?.value
                await cleanup.value
            }
        }
        begin(next, store: store ?? .shared, requestID: requestID, viewingID: viewingID)
        return true
    }

    /// The channel before one that was given up. Nothing of it is open yet.
    private(set) var isHolding = false

    /// A channel that is still opening gives way to one that is looked up now.
    /// `before`, which was on before it, is the channel again and keeps its
    /// viewing, but opens only if the next one comes to nothing.
    func giveUpOpening(for before: LiveTVChannel?) {
        guard channel != nil else { return }
        guard let before else {
            #if os(tvOS)
            let last = lastChannel
            defer { lastChannel = last }
            #endif
            return stop()
        }
        retire()
        view(before, returns: true)
        channel = before
        livePhase = .tuning
        liveStatus = .tuning
        isHolding = true
    }

    /// A remote's launch failed, or the viewer took it back, and nothing may
    /// start later by itself: back to the channel that was on before it, or to
    /// none.
    func leaveLaunch(for before: LiveTVChannel?, hasFailed: Bool) {
        guard let failed = channel else { return }
        guard let before else { return stop() }
        let hasOpened = !isHolding
        begin(before, store: store ?? .shared, returns: true)
        guard hasOpened, hasFailed else { return }
        notice = LiveTVMessage(title: .tvLiveSwitchFailed(AppLanguage.isolated(failed.displayName)))
    }

    private func view(_ next: LiveTVChannel, requestID: String? = nil, viewingID: String? = nil, returns: Bool = false) {
        if let viewing {
            earlierViewings[viewing.channelID] = viewing
            noteEnd(of: viewing.id)
        }
        if !returns { refusedViewing = nil }
        // Whoever changes channel here leaves the other rooms.
        share(nil)
        viewing = (returns ? earlierViewings[next.id] : nil) ?? LiveTVViewing(
            id: viewingID ?? UUID().uuidString.lowercased(), channelID: next.id, requestID: requestID
        )
    }

    // MARK: What the server has open

    /// What a viewing had open when it ended here. Each is done once the
    /// server has confirmed the end of that.
    @ObservationIgnored private var endings: [String: (id: UUID, work: Task<Void, Never>)] = [:]

    /// The channel stays on without a stream: it waits for the next one, for
    /// the app to come back, or for the viewer to try it again.
    var hasGivenUpStream: Bool {
        #if os(iOS)
        if isAway { return true }
        #endif
        return isHolding || controlFailure != nil
    }

    /// Called before anything of `viewing` closes, and for one that failed.
    func noteEnd(of viewing: String) {
        let live = live, moment = live.openSessions, model = scheduled?.model, id = UUID()
        let library = model.map { model in Task { await model.channelSessions } }
        endings[viewing] = (id, Task { [weak self] in
            func wait(until isOver: () async -> Bool) async {
                while await !isOver() { try? await Task.sleep(for: .milliseconds(100)) }
            }
            // Back on its channel before the next one was ready, a new viewing
            // takes over the session that never ended.
            await wait { live.openSessions.hasEnded(since: moment, but: self?.viewing?.id == viewing ? nil : live.session?.id) }
            if let model, let moment = await library?.value {
                // The same player goes on with the next scheduled channel.
                await wait {
                    if self?.scheduled?.model !== model { return true }
                    return await model.channelSessions.hasEnded(since: moment)
                }
                if self?.scheduled?.model !== model {
                    await model.waitForCleanupCompletion()
                    await wait { await model.channelSessions.isEmpty }
                }
            }
            if self?.endings[viewing]?.id == id { self?.endings[viewing] = nil }
        })
    }

    /// Waits until the server has confirmed the end of everything that
    /// `viewing` had open, or that any earlier one had.
    /// - Returns: Whether it has.
    func hasEnded(_ viewing: String? = nil, before deadline: ContinuousClock.Instant? = nil) async -> Bool {
        let awaited = Set(endings.filter { viewing == nil || $0.key == viewing }.map(\.value.id))
        while endings.values.contains(where: { awaited.contains($0.id) }) {
            guard !Task.isCancelled, deadline.map({ .now < $0 }) ?? true else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func noteRefusedViewing() {
        if let viewing, let trouble = live.refusal { refusedViewing = (viewing, trouble) }
    }

    /// `returns`: a refused change goes back to `next`.
    private func begin(
        _ next: LiveTVChannel, store: LiveTVStore, requestID: String? = nil, viewingID: String? = nil, returns: Bool = false
    ) {
        isHolding = false
        view(next, requestID: requestID, viewingID: viewingID, returns: returns)
        speedTests.playbackStarting(by: self)
        #if os(tvOS)
        // On a phone's login none of the player's settings are this TV's.
        PlayerSettings.shared.setBorrowed(TokenStore.shared.temporaryOwnerSnapshot != nil)
        #endif
        connectionUse = .loading
        notice = nil
        self.store = store
        if !followsStore {
            followsStore = true
            store.activate()
        }
        #if os(iOS)
        wasElsewhere = !isOnSpeaker()
        #endif
        if !next.isLive {
            startScheduled(next, store: store)
            return
        }
        let before = channel?.isLive == false && phase != .failed ? channel : nil
        #if os(tvOS)
        // Before the player goes, which ends its timer.
        let sleepSeconds = scheduled?.model.sleepTimer.remainingSeconds ?? 0
        #endif
        // Also drops a scheduled channel that is still on its way.
        if scheduled != nil { retire() } else { generation += 1 }
        clearPicture()
        channel = next
        #if os(tvOS)
        keepSleepTimer(sleepSeconds)
        #endif
        audioHold.isOn = true
        live.watch(next, after: closing, from: before)
    }

    /// "Try again", after Silo stopped trying by itself.
    func retry() {
        guard let channel, phase == .failed else { return }
        if channel.isLive { live.tryAgain() } else { scheduled?.session.verify() }
    }

    private func startScheduled(_ next: LiveTVChannel, store: LiveTVStore) {
        if let scheduled, scheduled.session.channelId != next.id {
            if phase == .playing, let channel { rememberRecent(channel) }
            live.leave() // A new pick: steps no longer count from a refused channel.
            channel = next
            scheduled.session.switchTo(channelId: next.id)
            scheduled.model.holdLiveChannel(false)
            scheduled.session.adopt(channel: next)
            return
        }

        // Wait for any in-flight stream grant to be returned. Another tap or
        // a profile change while waiting must not open a stale library player.
        #if os(tvOS)
        // Before the player goes, which ends its timer.
        let sleepSeconds = scheduled?.model.sleepTimer.remainingSeconds ?? 0
        #endif
        retire()
        #if os(tvOS)
        // It runs on meanwhile, also when another pick comes before the player.
        keepSleepTimer(sleepSeconds)
        #endif
        channel = next
        livePhase = .tuning
        liveStatus = .tuning
        let ticket = generation
        let previous = closing
        closing = Task { [self, store] in
            await previous?.value
            guard generation == ticket else { return }
            let model = PlayerViewModel()
            #if os(tvOS)
            TVControlReceiver.shared.registerPlayer(model, contentId: "")
            #else
            model.playerPresentationDidAppear()
            #endif
            let session = LiveChannelSession.open(next.id, in: model, store: store, selection: next) {
                [weak self, weak store] channel in
                guard let self, let store, generation == ticket else { return }
                tune(channel, store: store)
            }
            scheduled = Scheduled(model: model, session: session)
            shareScheduled()
            #if os(tvOS)
            let sleepSeconds = liveSleepTimer.remainingSeconds
            liveSleepTimer.cancel()
            keepSleepTimer(sleepSeconds)
            #endif
            #if os(iOS)
            system.show(model, of: self)
            #endif
            if livePaused { pauseHere(true) }
        }
    }

    private func rememberRecent(_ channel: LiveTVChannel) {
        recent.removeAll { $0.id == channel.id }
        recent.insert(channel, at: 0)
        recent = Array(recent.prefix(7))
        #if os(tvOS)
        LiveTVRecentStore().note(channel.id)
        rows.historyChanged()
        #endif
    }

    // MARK: The live picture

    /// The session moved on: open its address, or say what it waits for.
    private func liveChanged() {
        if live.state != .idle {
            if let back = live.channel, back.id != viewing?.channelID {
                noteRefusedViewing()
                view(back, returns: true)
            }
            channel = live.channel
        }
        hasCaptions = direct?.hasCaptions ?? (live.session?.inventory?.captions.isEmpty == false)
        if case .ready(let next) = live.state, next != load { open(next) }
        refresh()
    }

    #if os(iOS)
    // MARK: Away from the app

    /// The app left the screen or the phone was locked. A playing channel
    /// goes on in the small window or as sound, and one that just lost its
    /// connection is still brought back. One that cannot gives its stream
    /// back, and the app returns to it.
    func appLeft() {
        guard channel != nil, !isAway, !paused, phase != .failed else { return }
        let hadPicture = scheduled?.model.hasStartedPlayback ?? live.hadPicture
        let goesOn = (phase == .playing || phase == .reconnecting && hadPicture)
            && PlayerSettings.shared.backgroundPlaybackEnabled
        if !goesOn, !PictureInPictureCoordinator.shared.isEngaged { giveBack() }
    }

    func appReturned() {
        guard isAway, let channel else { return hurry(reverify: true) }
        isAway = false
        let isQuiet = hasMovedToSpeaker
        begin(channel, store: store ?? .shared)
        if isQuiet { pauseHere(true) }
    }

    /// The small window closed, or never opened. Closing it pauses the
    /// channel, and then only Play goes on with it. One that still plays goes
    /// on as sound where the viewer allows that.
    func pictureInPictureEnded(away: Bool = UIApplication.shared.applicationState == .background) {
        guard away else { return }
        let plays = scheduled.map { $0.model.isPlaying || $0.model.isLoading }
            ?? direct.map { [.moving, .waiting].contains($0.motion) } ?? (player.timeControlStatus != .paused)
        if plays {
            if !PlayerSettings.shared.backgroundPlaybackEnabled { giveBack() }
            return
        }
        if isOpen {
            isInterrupted = false
            if !livePaused { hold() }
        }
        // The open window counted as use of the profile, also while paused.
        notePlayback(false)
    }

    private func observeSoundOutput() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                if reason == .oldDeviceUnavailable { self?.outputLost() } else { self?.noteOutput() }
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            func value(_ key: String) -> UInt? { note.userInfo?[key] as? UInt }
            let type = value(AVAudioSessionInterruptionTypeKey).flatMap(AVAudioSession.InterruptionType.init)
            let reason = value(AVAudioSessionInterruptionReasonKey).flatMap(AVAudioSession.InterruptionReason.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: value(AVAudioSessionInterruptionOptionKey) ?? 0)
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.interruptionBegan(lostHeadphones: reason == .routeDisconnected)
                case .ended: self?.interruptionEnded(mayResume: options.contains(.shouldResume))
                default: break
                }
            }
        }
    }

    /// The viewer put headphones on or chose another speaker while it plays.
    private func noteOutput() {
        if mustLeaveDirect, receiverCheck == nil {
            // The sound output changes before the screen says that it is mirrored.
            receiverCheck = scheduler.schedule(after: 1.5) { [weak self] in
                guard let self else { return }
                receiverCheck = nil
                if mustLeaveDirect { live.leaveOutDirect() }
            }
        }
        if isPlaying, !isAway, !isInterrupted { wasElsewhere = !isOnSpeaker() }
    }

    /// Where the server has no playlist, the sound alone goes to the receiver.
    private var mustLeaveDirect: Bool { direct != nil && LiveTVAirPlay.isOn && !live.triedFormsAgain }

    /// Headphones unplugged, out of reach or out of the ear: the viewer's
    /// pause, whatever the channel is doing. While it is brought back, and
    /// between two programs, there is nothing that iOS could pause itself.
    private func outputLost() {
        if !paused || wasJustFoundPaused { outputLostAt = scheduler.now }
        foundPausedAt = nil
        pauseHere(true)
    }

    func interruptionBegan(lostHeadphones: Bool) {
        if lostHeadphones { return outputLost() }
        guard isRunning else { return }
        outputReturn?.cancel()
        // A call can take the headphones before iOS says that it is one. The
        // library player also pauses itself, and then still means to play.
        let isViewersPause = paused && !wasJustFoundPaused && !isRecent(outputLostAt)
            && scheduled?.model.aetherPlaybackController.shouldPlayWhenReady != true
        if isViewersPause { return }
        if scheduled == nil { pauseHere(true) }
        isInterrupted = true
    }

    func interruptionEnded(mayResume: Bool) {
        guard isInterrupted else { return }
        isInterrupted = false
        if mayResume {
            resume(tries: 3)
        } else if hasMovedToSpeaker {
            pauseHere(true)
        }
    }

    /// Bluetooth takes a moment to come back from a call. If the headphones
    /// do not, the channel waits for Play.
    private func resume(tries: Int) {
        guard hasMovedToSpeaker else {
            // A call also ends the tries for a channel that never had a picture.
            if scheduled == nil, livePhase == .failed { return retry() }
            return pauseHere(false)
        }
        pauseHere(true)
        guard tries > 0 else { return }
        outputReturn = scheduler.schedule(after: 1) { [weak self] in
            if self?.paused == true { self?.resume(tries: tries - 1) }
        }
    }

    private func giveBack() {
        isAway = true
        if let viewing { noteEnd(of: viewing.id) }
        retire()
        notePlayback(false)
    }

    /// Follows starts and stops for the time away, in the background too. An
    /// open small window counts as use, also while it is paused.
    private func observePlaying() {
        let playing = withObservationTracking { isPlaying } onChange: { [weak self] in
            Task { @MainActor in self?.observePlaying() }
        }
        guard playing != wasPlaying else { return }
        wasPlaying = playing
        noteOutput()
        if playing || !PictureInPictureCoordinator.shared.isEngaged {
            notePlayback(playing)
        }
    }
    #endif

    private func open(_ next: LiveTVStreamController.Load) {
        // A receiver was chosen while the channel started.
        if next.isDirect, LiveTVAirPlay.isOn, !live.triedFormsAgain { return live.leaveOutDirect() }
        load = next
        loadPlayed = false
        stalledSince = nil
        isFlowing = false
        askedAt = nil
        undisturbed = nil
        isMoved = false
        keptFrom = nil
        #if os(iOS)
        // A live tune can be the first media playback after launch.
        // AVPlayer activates the session when it starts playing.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        #endif
        if next.isDirect { openDirect(next.url) } else { openPlaylist(next.url) }
        #if os(iOS)
        if hasMovedToSpeaker { pauseHere(true) }
        #endif
        if let resumed, scheduler.now.timeIntervalSince(resumed.at) < Self.lostInPause {
            sayRestarted(tooLong: resumed.after >= live.session?.pauseLimit ?? .infinity)
        }
        resumed = nil
        if !livePaused, direct == nil { player.play() }
        if watch == nil { watchPicture() }
    }

    private func openPlaylist(_ url: URL) {
        releaseScreen()
        let item = AVPlayerItem(url: url)
        lastItem = item
        // Remove the tuning card as playback starts, and notice a stall,
        // without waiting for the next look at the player.
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak item] _, _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, lastItem === item else { return }
                moved()
            }
        }
        player.replaceCurrentItem(with: item)
        // Last, so that somebody holds the audio session throughout.
        closeDirect()
    }

    private func openDirect(_ url: URL) {
        closePlaylist()
        guard let picture = try? directPicture ?? makeDirect() else { return live.leaveOutDirect() }
        directPicture = picture
        direct = picture
        #if os(tvOS)
        applyVideoGravity()
        applyVolume()
        #endif
        picture.onChange = { [weak self, weak picture] in
            guard let self, let picture, direct === picture else { return }
            hasCaptions = picture.hasCaptions
            #if os(tvOS)
            if audioTracks != picture.audioTracks { audioTracks = picture.audioTracks }
            #endif
            showsDirectCaptions = picture.showsCaptions
            moved()
        }
        showsDirectCaptions = picture.showsCaptions
        picture.open(url, window: live.session?.timeshiftWindowSeconds ?? 0, plays: !livePaused, switchesScreen: matchScreen())
    }

    /// Asks the TV for the channel's dynamic range and frame rate, as far as
    /// the settings say, before its picture is opened. True when that is
    /// another mode than before.
    private func matchScreen() -> Bool {
        #if os(tvOS)
        let settings = PlayerSettings.shared, source = live.session?.playback?.source
        let rate = settings.channelMatchFrameRate ? source?.screenRate(smooth: settings.deinterlaceFieldRate != .film) : nil
        let mode = ScreenMode(range: settings.channelMatchDynamicRange ? source?.dynamicRange ?? "sdr" : nil,
                              rate: rate.map { ($0 * 100).rounded() })
        display.configure(rate: rate != nil, range: mode.range != nil, fps: rate, format: mode.range, asksForBoth: true)
        defer { screenMode = mode }
        return mode != screenMode
        #else
        return false
        #endif
    }

    /// The TV goes back to its own picture mode.
    private func releaseScreen() {
        #if os(tvOS)
        display.clear()
        screenMode = ScreenMode()
        #endif
    }

    private func closePlaylist() {
        statusObservation = nil
        lastItem = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func closeDirect() {
        guard let direct else { return }
        self.direct = nil
        direct.onChange = {}
        direct.close()
        #if os(tvOS)
        // They were that picture's.
        audioTracks = []
        #endif
    }

    /// Closed captions of the channel's own stream. A playlist's are the item's.
    func toggleDirectCaptions() {
        guard let direct else { return }
        direct.showsCaptions.toggle()
        showsDirectCaptions = direct.showsCaptions
    }

    var keepsRewind: Bool { live.session.map { $0.timeshiftWindowSeconds > 0 } ?? false }

    /// A player holds the channel, with or without a picture yet.
    var isOpen: Bool { direct != nil || lastItem != nil }

    /// Nil when what was opened is no longer what the player has.
    private var motion: LiveTVMotion? {
        if let direct { return direct.motion }
        guard let item = lastItem, player.currentItem === item else { return nil }
        if item.status == .failed { return .failed }
        switch player.timeControlStatus {
        case .playing: return .moving
        case .paused: return .paused
        default: return .waiting
        }
    }

    /// It failed for want of an answer, which says nothing about the stream.
    private var wasNotReached: Bool {
        if let direct { return direct.wasNotReached }
        return lastItem?.error.map(Self.isUnreached) ?? false
    }

    static func isUnreached(_ error: Error) -> Bool {
        let codes: Set<URLError.Code> = [.timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                                         .networkConnectionLost, .notConnectedToInternet]
        return (error as? URLError).map { codes.contains($0.code) } ?? false
    }

    /// The player reports a change by itself.
    private func moved() {
        if !loadPlayed || (!livePaused && motion != .paused) { look() }
    }

    private func watchPicture() {
        watch = scheduler.schedule(after: 1) { [weak self] in
            guard let self else { return }
            watch = nil
            guard isOpen else { return }
            look()
            watchPicture()
        }
    }

    /// Whatever paused the player may still say so.
    private var wasJustFoundPaused: Bool { isRecent(foundPausedAt) }

    private func isRecent(_ moment: Date?) -> Bool {
        moment.map { scheduler.now.timeIntervalSince($0) < Self.stallGrace } ?? false
    }

    /// Reads what the player is doing and tells the session.
    private func look() {
        guard let motion else { return }
        if motion == .paused, !loadShown, direct?.hasPicture ?? videoLayer.isReadyForDisplay { loadShown = true }
        measureRewind()
        // Play in the Picture in Picture window reaches only the player, and
        // does nothing there once the stream has closed. For a moment after a
        // pause the player can still tell of the Play before it.
        let runs = direct?.isPlaying ?? (player.rate != 0)
        if livePaused, runs, !isRecent(pause?.at) { play() }
        switch motion {
        case .failed:
            breakOff()
        case .moving:
            stalledSince = nil
            if !loadPlayed { pictureStarted() }
            live.stallEnded()
            // What the player still does for a seek or Play is no stall.
            if !isRecent(askedAt) { isFlowing = true }
            live.pictureIsMoving()
        // After a call the engine plays once it has the sound back.
        case .paused where loadPlayed && !livePaused && (direct == nil || !isRecent(askedAt)):
            // A stream that closed pauses at its end.
            if hasFailed || lastItem?.duration.isNumeric == true {
                breakOff()
            } else {
                hold()
                foundPausedAt = scheduler.now
            }
        case .waiting where loadPlayed && !livePaused:
            if isFlowing {
                isFlowing = false
                live.stallBegan()
                // The channel goes on meanwhile. Only the viewer catches up with it.
                isMoved = true
            }
            stalledSince = stalledSince ?? scheduler.now
            if !pictureStands { live.pictureStopped(failed: false) }
        default:
            break
        }
        refresh()
    }

    private func pictureStarted() {
        loadPlayed = true
        guard let channel else { return }
        rememberRecent(channel)
        Task { await LiveTVStore.shared.rememberChannel(channel.id) }
    }

    /// Pause, Play and seek end a stall.
    private func viewerActed() {
        isFlowing = false
        askedAt = scheduler.now
        live.stallEnded()
    }

    private func refresh() {
        switch live.state {
        case .idle:
            guard channel?.isLive != false else { return }
            livePhase = .idle
            liveStatus = nil
        case .starting:
            livePhase = .tuning
            liveStatus = .tuning
        case .stopped(let trouble):
            clearPicture()
            releaseScreen()
            livePhase = .failed
            liveStatus = .stopped(trouble)
        case .ready, .waiting:
            if pictureStands {
                livePhase = .playing
                liveStatus = nil
            } else if case .waiting(let trouble) = live.state {
                livePhase = .reconnecting
                liveStatus = .waiting(for: trouble, hadPicture: live.hadPicture)
            } else if live.recovering {
                livePhase = .reconnecting
                liveStatus = .reconnecting
            } else if !loadPlayed {
                livePhase = .tuning
                liveStatus = .tuning
            }
        }
        #if os(iOS)
        if live.state != .idle, let channel {
            system.showLive(self, title: store?.nowAndNext(for: channel.id).now.flatMap { $0.hasListing ? $0.program?.title : nil })
        }
        #endif
    }

    func playbackFailed(_ item: AVPlayerItem?) {
        if let item, item === lastItem { breakOff() }
    }

    /// The picture cannot go on by itself.
    private func breakOff() {
        stalledSince = .distantPast
        if wasJustFoundPaused {
            // The pause was this failure. A later one leaves the pause alone.
            foundPausedAt = nil
            livePaused = false
            live.isPaused = false
        }
        live.pictureStopped(failed: true, notReached: wasNotReached)
        refresh()
    }

    func ended(id: String, reason: String?) {
        live.sessionEnded(id: id, reason: reason)
    }

    // MARK: Pause and rewind

    func togglePause() {
        guard phase == .playing || paused, !handToRooms(plays: paused) else { return }
        if let scheduled, phase == .playing { scheduled.model.togglePlayPause(); return }
        setPaused(!paused)
    }

    /// Something is on, or comes by itself: a scheduled channel goes on after a gap.
    var isRunning: Bool { scheduled != nil || (channel != nil && livePhase != .failed && livePhase != .idle) }

    /// Pause and Play from a headset or the lock screen, which count also
    /// while the channel opens or is brought back: it then comes up paused.
    func setPaused(_ pauses: Bool) {
        guard isRunning, pauses == paused || !handToRooms(plays: !pauses) else { return }
        pauseHere(pauses)
    }

    /// A call or the sleep timer pauses this screen alone.
    private func pauseHere(_ pauses: Bool) {
        guard isRunning else { return }
        #if os(iOS)
        outputReturn?.cancel()
        #endif
        if let model = scheduled?.model {
            onlyHere {
                if pauses {
                    model.handleNowPlayingPause()
                } else if model.liveChannelWaitsForPlay {
                    model.handleNowPlayingPlay()
                }
            }
        } else if pauses != livePaused {
            if pauses { hold() } else { play() }
        }
    }

    private func hold() {
        viewerActed()
        livePaused = true
        live.isPaused = true
        isMoved = true
        pause = (scheduler.now, rewind, scheduler.now)
        resumed = nil
        if let direct { direct.pause() } else { player.pause() }
        refresh()
    }

    private func play() {
        viewerActed()
        livePaused = false
        foundPausedAt = nil
        isInterrupted = false
        #if os(iOS)
        wasElsewhere = !isOnSpeaker()
        outputLostAt = nil
        #endif
        let ended = pause
        pause = nil
        let found = live.resume()
        if found != .goesOn {
            loadPlayed = false
            sayRestarted(tooLong: found == .pausedTooLong)
        } else {
            resumed = ended.map { (scheduler.now, scheduler.now.timeIntervalSince($0.at)) }
            if direct?.timeline != nil { measureRewind() }
            if live.session?.timeshiftWindowSeconds != 0, let resumed, let ended, let held = ended.rewind,
               isLost(held, after: resumed.at.timeIntervalSince(ended.placed)) {
                notice = LiveTVMessage(title: .tvLivePausedPastWindow)
                seek(to: rewind?.earliest ?? 0)
            } else if rewind == nil, direct == nil {
                // Nothing was kept meanwhile: go on where the channel is.
                player.seek(to: .positiveInfinity)
            }
            if let direct, let load, !keepsRewind, loadPlayed {
                loadPlayed = false
                direct.open(load.url, window: 0, plays: true, switchesScreen: false)
            } else if let direct {
                direct.play()
            } else {
                player.play()
            }
        }
        refresh()
    }

    /// What this device keeps can be less than the window, when space runs out.
    private func isLost(_ held: LiveTVRewind, after pause: TimeInterval) -> Bool {
        guard direct?.timeline != nil, let rewind else { return held.isLost(after: pause) }
        return held.position < rewind.start
    }

    /// The stream ended in a pause: the channel comes back at live.
    private func sayRestarted(tooLong: Bool) {
        notice = LiveTVMessage(title: tooLong ? .tvLivePausedTooLong : .tvLiveRestarted)
    }

    func goLive() {
        if canSeek { catchUp() }
    }

    /// To the live point, also while nothing else may be sought.
    func catchUp() {
        if let model = scheduled?.model {
            // Between two programs there is no point to go to, and the next one
            // must not come up paused.
            guard model.liveChannelPlay != nil else { return model.holdLiveChannel(false) }
            return onlyHere { model.goToLiveChannelPoint() }
        }
        // Going to live says nothing about what a long pause skipped.
        pause = nil
        if livePaused { play() }
        seek(to: .infinity)
    }

    /// A remote's "Go live": to the live point, and plays, from a pause too.
    /// Play alone does that for a channel with nothing to rewind.
    func goLiveAndPlay() {
        if canSeek || (isShared && !paused) { catchUp() } else { setPaused(false) }
    }

    /// Back or forward through what the channel keeps, never past live.
    func skip(by seconds: Double) {
        guard !isShared else { return }
        if let scheduled {
            _ = seconds < 0 ? scheduled.model.skipBackward(-seconds) : scheduled.model.skipForward(seconds)
        } else if let rewind {
            seek(to: rewind.position + seconds)
        }
    }

    /// `seconds` on the time line of ``rewind``.
    func seek(to seconds: Double) {
        guard isOpen, var next = rewind else { return }
        viewerActed()
        isMoved = true
        next.position = next.clamped(seconds)
        set(next)
        measured = false
        if livePaused { pause?.rewind = next; pause?.placed = scheduler.now }
        let atLive = next.position >= next.live
        if let direct {
            let sought = load
            seeks += 1
            let seek = seeks
            Task {
                await direct.seek(to: next.position)
                if atLive, seek == seeks, load == sought, !livePaused { isMoved = false }
            }
            return
        }
        guard let item = lastItem else { return }
        item.seek(to: CMTime(seconds: next.position, preferredTimescale: 600)) { [weak self] landed in
            Task { @MainActor in
                if landed, atLive, let self, item === self.lastItem, !self.livePaused { self.isMoved = false }
            }
        }
    }

    private func measureRewind() {
        let now = scheduler.now
        let undisturbedNow = undisturbed.map { $0.position + now.timeIntervalSince($0.at) }
        guard let window = live.session?.timeshiftWindowSeconds, window > 0,
              let (position, range) = direct.map(\.timeline) ?? lastItem.flatMap(timeline) else {
            // The system forgets the ranges of a stream paused for a while.
            // What the channel keeps goes on moving with the clock.
            if livePaused, live.session?.timeshiftWindowSeconds != 0, var kept = rewind, let undisturbedNow {
                kept.live = undisturbedNow
                kept.start = max(kept.start, undisturbedNow - kept.length)
                set(kept)
            } else {
                set(nil)
            }
            return
        }
        // The small window skips without asking here.
        if direct != nil, !isMoved, let undisturbedNow, undisturbedNow - position > LiveTVRewind.behindLive { isMoved = true }
        if !isMoved { undisturbed = (now, position) }
        let live = min(range.upperBound, isMoved ? undisturbedNow ?? position : position)
        var next = LiveTVRewind(start: min(range.lowerBound, live), live: live, position: position, length: Double(window))
        if direct != nil {
            // The server can shorten the window while the channel plays.
            next.start = max(next.start, live - next.length)
            let from = keptFrom ?? range.lowerBound
            keptFrom = from
            // Half of a short window always stays in reach.
            next.room = min(LiveTVRewind.room(kept: range.upperBound - next.start, of: next.length, dropped: range.lowerBound - from),
                            (live - next.start) / 2)
        }
        set(next)
    }

    private func set(_ next: LiveTVRewind?) {
        rewind = next
        measured = true
        if liveCanSeek != (next != nil) { liveCanSeek = next != nil }
        let behind = next?.isBehind == true
        if liveBehindLive != behind { liveBehindLive = behind }
    }

    private func clearPicture() {
        viewerActed()
        watch?.cancel()
        watch = nil
        load = nil
        loadPlayed = false
        closeDirect()
        closePlaylist()
        livePaused = false
        foundPausedAt = nil
        isInterrupted = false
        pause = nil
        resumed = nil
        set(nil)
        hasCaptions = false
        #if os(tvOS)
        audioTracks = []
        #endif
    }

    private func retire(releaseWithin limit: TimeInterval = retirementLimit) {
        generation += 1
        #if os(iOS)
        system.clearLive(self)
        #endif
        let departing = scheduled
        if let departing {
            if phase == .playing, let channel { rememberRecent(channel) }
            departing.session.close()
            scheduled = nil
            #if os(tvOS)
            TVControlReceiver.shared.unregisterPlayer(departing.model)
            #endif
            // Also when its picture is in the small window, which this closes.
            departing.model.cleanup()
        }
        audioHold.isOn = false
        clearPicture()
        releaseScreen()
        live.leave()
        #if os(tvOS)
        pendingRetirements += 1
        #endif
        let earlier = closing
        let closing = Task {
            await earlier?.value
            await departing?.model.waitForCleanupCompletion()
            await live.stopped()
        }
        self.closing = closing
        let previous = operation
        let operation = Task {
            await previous?.value
            await closing.value
            await live.settled()
        }
        self.operation = operation
        retirement = Task {
            await finished(operation, within: limit)
            #if os(tvOS)
            pendingRetirements -= 1
            #endif
        }
    }

    /// Returns once `work` is done or the limit is reached. The work goes on.
    private func finished(_ work: Task<Void, Never>, within limit: TimeInterval) async {
        await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
            var waiting: CheckedContinuation<Void, Never>? = next
            let proceed: @MainActor () -> Void = {
                waiting?.resume()
                waiting = nil
            }
            let timer = scheduler.schedule(after: limit, proceed)
            Task {
                await work.value
                timer.cancel()
                proceed()
            }
        }
    }

    /// Waits until the server has answered for everything this player had open,
    /// also a start that was still on its way. One that gives no answer does not
    /// hold it longer than `limit`.
    func settled(within limit: TimeInterval) async {
        if let operation { await finished(operation, within: limit) }
    }

    /// `limit`: how long a film or another login waits for the server's answer.
    func stop(releaseWithin limit: TimeInterval = retirementLimit) {
        guard channel != nil else { return }
        #if os(tvOS)
        lastChannel = channel
        listChoice = nil
        sleepTimer.cancel()
        if coverPresented { closeCover() }
        #endif
        if let viewing { noteEnd(of: viewing.id) }
        retire(releaseWithin: limit)
        share(nil)
        channel = nil
        isHolding = false
        viewing = nil
        earlierViewings = [:]
        #if os(tvOS)
        remoteVolume = 1
        remoteMuted = false
        PlayerSettings.shared.setBorrowed(false)
        #endif
        if followsStore {
            followsStore = false
            store?.deactivate()
        }
        #if os(iOS)
        expanded = false
        isAway = false
        #endif
        notice = nil
        livePhase = .idle
        liveStatus = nil
    }

    /// Gives the stream back before `change`, but does not wait long for the
    /// server's answer. No tune is taken until the change is over, also when
    /// it was refused.
    func stopBeforeSwitch<Result>(_ change: @MainActor () async throws -> Result) async rethrows -> Result {
        profileSwitches += 1
        defer { profileSwitches -= 1 }
        stop()
        await retirement?.value
        return try await change()
    }

    /// Recents are local to this player. Drop old names on access changes.
    func lineupChanged(to revision: String) {
        if lineupRevision != nil, lineupRevision != revision { recent = [] }
        #if os(tvOS)
        if lineupRevision != nil, lineupRevision != revision {
            rows.lineupChanged()
            // They also say which channel was before this one.
            if let store { rows.refresh(for: channel, store: store) }
        }
        #endif
        lineupRevision = revision
    }

    func reset() {
        lineupRevision = nil
        stop()
        recent = []
        #if os(tvOS)
        rows.reset()
        #endif
        #if os(tvOS)
        lastChannel = nil
        #endif
    }
}
#endif
