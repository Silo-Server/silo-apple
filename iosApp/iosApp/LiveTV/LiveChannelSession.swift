import Foundation
import os

/// What a channel session asks of the player it drives.
@MainActor
protocol LiveChannelPlayer: AnyObject {
    /// Prepare the next title without starting a second session. Nil cancels it.
    func preloadChannelProgram(_ program: LiveTVProgram?)
    /// Starts one play, after stopping the one before it. Called once per play
    /// and once more for each retry of a play that did not start.
    func startLiveChannelPlay(_ play: LiveChannelPlay)
    /// The tune answered again for the play on screen.
    func updateLiveChannelTune(_ tune: LiveTVOnAir, playKey: String)
    /// Nothing plays now: stop the stream and its session. `beforeAnother`
    /// when a play of another channel is on its way, which takes over what
    /// the player has set up: the TV's picture mode and the sound.
    func stopLiveChannelPlay(beforeAnother: Bool)
}

extension PlayerViewModel: LiveChannelPlayer {}

/// Keeps one player on one channel: tunes it, starts each program once,
/// shows a card when nothing can play, and moves between channels.
///
/// The tuner decides *what* is on; this decides what the player does about
/// it. Every event from the player carries the key of the play it belongs
/// to, and an event of an earlier play changes nothing.
@MainActor
@Observable
final class LiveChannelSession {
    /// What the viewer sees.
    enum Phase: Equatable {
        case tuning
        /// A program is playing or starting.
        case playing
        /// Nothing is scheduled, or the file ended before its slot (`between`).
        case nothingPlaying(between: Bool)
        /// The tune keeps failing; trying again.
        case unreachable
        /// The channel is not in the profile's lineup.
        case channelGone
        /// The program did not start. `transient` tries the same program
        /// again shortly; otherwise the channel continues with the next one,
        /// and `reason` says why this one doesn't play, when that is known.
        case startFailed(transient: Bool, reason: String? = nil)

        /// The tuner hands a program to the decoder before its picture moves.
        /// Keep the tuning feedback and the channel actions up until then.
        func displayed(showsPicture: Bool) -> Self {
            self == .playing && !showsPicture ? .tuning : self
        }
    }

    struct Dependencies {
        var tune: ChannelTuner.Tune
        var isNotFound: (Error) -> Bool
        var channel: (_ id: String) -> LiveTVChannel?
        var neighbour: (_ channelId: String, _ step: Int) -> LiveTVChannel?
        var onSelect: ((LiveTVChannel) -> Void)? = nil
        /// `tv.last_channel` as last read; nil when this device holds none.
        var storedLastChannelId: () -> String?
        var rememberChannel: (_ channelId: String) -> Void
        var noteAnswer: (_ tune: LiveTVOnAir) -> Void
        /// The session is on `channelId` now (nil: on none). Whoever shows
        /// what is on now and next keeps that channel's row current.
        var watch: (_ channelId: String?) -> Void = { _ in }
        /// A new program started on the watched channel: "next" moved on.
        var programChanged: () -> Void = {}
        var nextProgram: (String) -> LiveTVProgram? = { _ in nil }
        var scheduler: LiveTVScheduler
    }

    // The channel is remembered once the viewer has stayed on it this long,
    // so going through the lineup writes nothing.
    static let lastChannelDwell: TimeInterval = 5
    /// Changes this close together settle on the last one.
    static let settle: TimeInterval = 0.3
    // How long a play that did not start waits before the next try; each
    // failure in a row waits longer.
    static let startRetry: [TimeInterval] = [5, 15, 30, 60]

    private(set) var channelId: String
    private(set) var phase: Phase = .tuning {
        didSet {
            guard phase != oldValue else { return }
            // The reason is in the viewer's language, and logs are English.
            let phase = if case .startFailed(let transient, _) = phase { Phase.startFailed(transient: transient) } else { phase }
            // One line per change of what the viewer sees, so a run can be
            // checked for a card between two programs.
            Self.logger.info("[CMP-TV] phase=\(String(describing: phase), privacy: .public)")
        }
    }
    /// The next program is seconds away, so nothing stays on the screen of the
    /// gap before it.
    private(set) var isShortGap = false
    private static let shortGap: TimeInterval = 30
    /// The play the player was last handed.
    private(set) var play: LiveChannelPlay?
    /// The channel this session shows, once known.
    private(set) var channel: LiveTVChannel?

    @ObservationIgnored weak var player: LiveChannelPlayer?
    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private var tuner: ChannelTuner!
    /// The player is set up for a play that has not come yet.
    @ObservationIgnored private var awaitsPlay = false
    @ObservationIgnored private var startFailures = 0
    @ObservationIgnored private var failure: (playKey: String, transient: Bool)?
    /// The program on now did not start because no stream is free.
    private(set) var failedForStreamLimit = false
    /// No start before this: the wait a failed start left behind. It holds
    /// across programs until a start is made.
    @ObservationIgnored private var startNotBefore: Date?
    @ObservationIgnored private var retryTimer: LiveTVTimer?
    @ObservationIgnored private var switchedAt = Date.distantPast
    @ObservationIgnored private var settleTimer: LiveTVTimer?
    @ObservationIgnored private var preloadTimer: LiveTVTimer?
    @ObservationIgnored private var dwellTimer: LiveTVTimer?
    @ObservationIgnored private var dwellChannelId: String?
    /// When the logo's showing for coming to this channel ends; nil until it
    /// began. The next program, a retry and a pause are the same visit.
    @ObservationIgnored private var tuneLogoEndsAt: Date?
    /// Undoes what `open` set up outside the session.
    @ObservationIgnored private var detach: (() -> Void)?

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo", category: "LiveTV"
    )

    init(channelId: String, dependencies: Dependencies) {
        self.channelId = channelId
        self.dependencies = dependencies
        self.channel = dependencies.channel(channelId)
        tuner = ChannelTuner(
            tune: dependencies.tune,
            isNotFound: dependencies.isNotFound,
            scheduler: dependencies.scheduler
        ) { [weak self] state in
            self?.apply(state)
        }
    }

    // MARK: Viewer

    func start() {
        dependencies.watch(channelId)
        tuner.start(channelId: channelId)
    }

    /// Leaves the channel. The player stops its own session when it closes.
    func stop() {
        cancelPreload()
        tuner.stop()
        settleTimer?.cancel()
        dependencies.watch(nil)
        clearRetry()
        clearDwell()
    }

    /// Moves to another channel in the same player.
    func switchTo(channelId next: String) {
        guard next != channelId else { return }
        cancelPreload()
        channelId = next
        tuneLogoEndsAt = nil
        channel = dependencies.channel(next)
        startFailures = 0
        failure = nil
        failedForStreamLimit = false
        startNotBefore = nil
        clearRetry()
        clearDwell()
        play = nil
        // The channel before goes quiet at once, not when the next answers.
        player?.stopLiveChannelPlay(beforeAnother: true)
        awaitsPlay = true
        phase = .tuning
        dependencies.watch(next)
        // A tune starts playback on the server. Channels the viewer only
        // passes through get none.
        let now = dependencies.scheduler.now
        let isPassing = now.timeIntervalSince(switchedAt) < Self.settle
        switchedAt = now
        settleTimer?.cancel()
        guard isPassing else { return tuner.start(channelId: next) }
        settleTimer = dependencies.scheduler.schedule(after: Self.settle) { [weak self] in
            self?.tuner.start(channelId: next)
        }
    }

    /// The owner chooses the transport. A scheduled tuner must never
    /// receive a live station, even when the current program is off air.
    func select(_ channel: LiveTVChannel) {
        if let onSelect = dependencies.onSelect {
            onSelect(channel)
        } else if !channel.isLive {
            switchTo(channelId: channel.id)
            adopt(channel: channel)
        }
    }

    /// The channel after this one in lineup order.
    func channelUp() {
        if let next = dependencies.neighbour(channelId, 1) { select(next) }
    }

    /// The channel before this one in lineup order.
    func channelDown() {
        if let next = dependencies.neighbour(channelId, -1) { select(next) }
    }

    var canChangeChannel: Bool {
        dependencies.neighbour(channelId, 1) != nil
    }

    /// Begins the one showing of the logo, of `seconds`, that the viewer gets
    /// for coming to the channel, unless it has begun. Returns what is left.
    func beginTuneLogo(for seconds: TimeInterval) -> TimeInterval {
        let now = dependencies.scheduler.now
        let end = tuneLogoEndsAt ?? now.addingTimeInterval(seconds)
        tuneLogoEndsAt = end
        return max(0, end.timeIntervalSince(now))
    }

    // MARK: The world moved

    /// The app is in front again, the device woke, the network or the events
    /// socket came back: check what is on, and nothing else. While the answer
    /// names the same program the player and its position are left alone.
    func verify() {
        tuner.verify()
    }

    /// The schedule may have changed. The tuner asks only when nothing is
    /// playing or the lineup changed.
    func scheduleMayHaveChanged(lineupChanged: Bool) {
        cancelPreload()
        if let play { schedulePreload(for: play) }
        tuner.scheduleMayHaveChanged(lineupChanged: lineupChanged)
    }

    /// The channel list was read: a channel that was unknown has a name now.
    func lineupDidLoad() {
        if let known = dependencies.channel(channelId) { channel = known }
    }

    /// A channel the profile hid from its lists still tunes by id; its name
    /// is read separately.
    func adopt(channel resolved: LiveTVChannel) {
        guard resolved.id == channelId else { return }
        channel = resolved
    }

    // MARK: Player events

    /// The file of the play named `playKey` ended.
    func playerEnded(playKey: String) {
        tuner.programEnded(playKey: playKey)
    }

    /// The play named `playKey` showed a picture.
    func playerStarted(playKey: String) {
        guard play?.playKey == playKey else { return }
        startFailures = 0
    }

    /// The play named `playKey` did not start, or stopped with an error.
    func playerFailed(playKey: String, transient: Bool, reason: String? = nil, isStreamLimit: Bool = false) {
        guard let play, play.playKey == playKey else { return }
        let delay = Self.startRetry[min(startFailures, Self.startRetry.count - 1)]
        startFailures += 1
        startNotBefore = dependencies.scheduler.now.addingTimeInterval(delay)
        failure = (playKey, transient)
        failedForStreamLimit = isStreamLimit
        phase = .startFailed(transient: transient, reason: reason)
        Self.logger.info("[CMP-TV] start-failed play=\(playKey, privacy: .public) transient=\(transient)")
        clearRetry()
        // The same start may work in a moment. A refusal fails the same way
        // until the schedule moves on, so it waits for the next program.
        guard transient else { return }
        retryTimer = dependencies.scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.retryTimer = nil
            // The tuner may have moved on to the next program while this
            // waited; its start is that program's, not a retry of this one.
            guard self.failure?.playKey == playKey, self.play?.playKey == playKey else { return }
            self.begin(self.play ?? play)
        }
    }

    // MARK: Tuner

    private func apply(_ state: ChannelTunerState) {
        guard state.channelId == channelId else { return }
        switch state {
        case .tuning:
            phase = .tuning
        case .onAir(_, let tune, let playKey):
            // The viewer came back to a channel whose tune was still out. Its
            // answer is this one, and asking again would start it twice.
            settleTimer?.cancel()
            dependencies.noteAnswer(tune)
            armDwell()
            if let play, play.playKey == playKey {
                // The same play: a newer measure of where the channel is.
                self.play?.tune = tune
                player?.updateLiveChannelTune(tune, playKey: playKey)
                return
            }
            dependencies.programChanged()
            let channel = self.channel ?? dependencies.channel(channelId) ?? LiveTVChannel(id: channelId, name: "")
            adoptNext(LiveChannelPlay(playKey: playKey, channel: channel, contentId: tune.mediaItemId, tune: tune))
        case .unavailable(_, let reason, let retryAt):
            clearDwell()
            dropPlay()
            isShortGap = reason == .between && retryAt.timeIntervalSince(dependencies.scheduler.now) <= Self.shortGap
            phase = .nothingPlaying(between: reason == .between)
        case .error:
            clearDwell()
            dropPlay()
            phase = .unreachable
        case .notFound:
            clearDwell()
            dropPlay()
            phase = .channelGone
        }
    }

    /// Nothing plays any more: forget the play and stop the player.
    private func dropPlay() {
        cancelPreload()
        clearRetry()
        failure = nil
        guard play != nil || awaitsPlay else { return }
        play = nil
        awaitsPlay = false
        player?.stopLiveChannelPlay(beforeAnother: false)
    }

    /// A new program is ready to start. After a failed start it waits out the
    /// failure's delay first, so a channel of unplayable programs does not
    /// hammer the server.
    private func adoptNext(_ next: LiveChannelPlay) {
        clearRetry()
        let wait = startNotBefore.map { max(0, $0.timeIntervalSince(dependencies.scheduler.now)) } ?? 0
        play = next
        guard wait > 0 else {
            begin(next)
            return
        }
        // The card of the program before says nothing about this one.
        phase = .tuning
        retryTimer = dependencies.scheduler.schedule(after: wait) { [weak self] in
            guard let self else { return }
            self.retryTimer = nil
            guard self.play?.playKey == next.playKey else { return }
            self.begin(self.play ?? next)
        }
    }

    private func begin(_ play: LiveChannelPlay) {
        failure = nil
        failedForStreamLimit = false
        startNotBefore = nil
        awaitsPlay = false
        phase = .playing
        player?.startLiveChannelPlay(play)
        schedulePreload(for: play)
    }

    private func cancelPreload() {
        preloadTimer?.cancel()
        preloadTimer = nil
        player?.preloadChannelProgram(nil)
    }

    private func schedulePreload(for play: LiveChannelPlay) {
        preloadTimer?.cancel()
        let end = play.tune.slotEndsOnDevice
        let delay = max(0, end.timeIntervalSince(dependencies.scheduler.now) - 8)
        preloadTimer = dependencies.scheduler.schedule(after: delay) { [weak self] in
            guard let self, self.play?.playKey == play.playKey,
                  dependencies.scheduler.now < end,
                  let next = dependencies.nextProgram(channelId),
                  next.channelId == channelId, next.startAt == play.tune.slotEndAt,
                  let id = next.mediaItemId, !id.isEmpty, id != play.contentId else { return }
            player?.preloadChannelProgram(next)
        }
    }

    private func clearRetry() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    // MARK: Last channel

    /// Remembers the channel for this device once the viewer has stayed on it.
    private func armDwell() {
        guard dwellChannelId != channelId else { return }
        clearDwell()
        let dwelling = channelId
        dwellChannelId = dwelling
        dwellTimer = dependencies.scheduler.schedule(after: Self.lastChannelDwell) { [weak self] in
            guard let self else { return }
            self.dwellTimer = nil
            guard self.channelId == dwelling, self.tuner.state?.onAir != nil,
                  self.dependencies.storedLastChannelId() != dwelling else { return }
            self.dependencies.rememberChannel(dwelling)
        }
    }

    private func clearDwell() {
        dwellTimer?.cancel()
        dwellTimer = nil
        dwellChannelId = nil
    }
}

extension LiveChannelSession {
    /// Puts `player` in channel mode and tunes the channel. The player stays
    /// for every program of it, and for other channels the viewer moves to.
    static func open(
        _ channelId: String, in player: PlayerViewModel, store: LiveTVStore,
        selection: LiveTVChannel? = nil, onSelect: ((LiveTVChannel) -> Void)? = nil
    ) -> LiveChannelSession {
        var dependencies = Dependencies.live(store: store)
        dependencies.onSelect = onSelect
        let session = LiveChannelSession(channelId: channelId, dependencies: dependencies)
        session.player = player
        player.prepareLiveChannel(session: session)
        store.activate()
        let observer = store.addScheduleObserver { [weak session] change in
            switch change {
            case .verify: session?.verify()
            case .mayHaveChanged(let lineupChanged): session?.scheduleMayHaveChanged(lineupChanged: lineupChanged)
            }
        }
        session.detach = { [weak store] in
            store?.removeScheduleObserver(observer)
            store?.deactivate()
        }
        // Start immediately using the guide's selection. Channel stepping
        // needs the complete lineup, even for a later guide page.
        if let selection { session.adopt(channel: selection) }
        session.start()
        #if os(iOS)
        if selection != nil { return session }
        #else
        if selection != nil && !store.usesLiveGuide { return session }
        #endif
        Task { [weak session] in
            guard let session, session.detach != nil else { return }
            // The lists name the channel and order the channel switcher. The
            // guide is not read for the player: what is on now and next
            // comes from the channel's own row.
            if selection == nil {
                await store.openLineup()
            } else {
                await store.loadLineup()
            }
            guard session.detach != nil else { return }
            session.lineupDidLoad()
            if session.channel == nil, let resolved = await store.resolveChannel(channelId) {
                guard session.detach != nil else { return }
                session.adopt(channel: resolved)
            }
        }
        return session
    }

    /// Leaves the channel for good: the player is closing.
    func close() {
        stop()
        detach?()
        detach = nil
    }
}

extension LiveChannelSession.Dependencies {
    /// The dependencies of a session over the profile's ``LiveTVStore``.
    @MainActor
    static func live(store: LiveTVStore) -> LiveChannelSession.Dependencies {
        LiveChannelSession.Dependencies(
            tune: { channelId, answer in
                Task { @MainActor in
                    do {
                        answer(.success(try await store.tuneScheduledChannel(channelId)))
                    } catch {
                        LiveTVFeatureStore.shared.noteRefusal(error)
                        answer(.failure(error))
                    }
                }
            },
            // Turned off reads as gone: the card says the channel is not
            // available and the entry points close behind it.
            isNotFound: { LiveTVRefusal($0) == .notFound || LiveTVRefusal($0) == .disabled },
            channel: { store.channel($0) },
            neighbour: { store.neighbour(of: $0, step: $1) },
            storedLastChannelId: { store.settings.lastChannelId },
            rememberChannel: { channelId in
                Task { await store.rememberChannel(channelId) }
            },
            noteAnswer: { tune in
                store.note(serverTime: tune.receivedAt.addingTimeInterval(tune.clockOffset), receivedAt: tune.receivedAt)
                store.note(lineupRevision: tune.lineupRevision)
            },
            watch: { store.watchChannel($0) },
            programChanged: { store.watchedProgramChanged() },
            nextProgram: { store.nowAndNext(for: $0).next?.program },
            scheduler: LiveTVSystemScheduler.shared
        )
    }
}
