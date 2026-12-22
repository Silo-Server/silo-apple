import AetherEngine
import AVFoundation
import OSLog

/// The difference between the engine's timeline and its player's own clock.
/// The engine publishes its position ten times a second and a little late, so
/// the largest difference seen lately is the true one.
struct AetherItemClock {
    private var recent: [Double] = []

    var offset: Double? { recent.max() }

    mutating func tick(published: Double, item: Double) {
        let difference = published - item
        guard difference.isFinite else { return }
        if let offset, abs(difference - offset) > 0.3 { recent.removeAll() }
        recent.append(difference)
        if recent.count > 20 { recent.removeFirst() }
    }
}

/// Whether AVPlayer starts at the moment it is given. It is documented to, but
/// not for every output and stream. Two starts in a row that did not are
/// enough to go without, which costs a seek for every correction.
struct AetherTimedStarts {
    static let tolerance = 0.1
    private var misses = 0

    var isTrusted: Bool { misses < 2 }

    /// - Parameter gap: How far off playback was a moment after its start, or
    ///   nil if the picture did not move.
    mutating func record(gap: Double?) {
        misses = gap.map { abs($0) <= Self.tolerance } == true ? 0 : misses + 1
    }
}

/// Where picture and sound go, as far as a start depends on it.
struct AetherSyncOutput {
    /// Another device shows the picture and keeps time by itself.
    let showsPictureElsewhere: Bool
    /// The kind of sound output, for the log. Never a device's name.
    let name: String

    /// AVPlayer starts a frame on time where it shows the picture itself. Its
    /// clock says what is seen and heard, also with sound over HDMI, AirPlay
    /// or Bluetooth that takes a while to get there. ``AetherTimedStarts``
    /// finds the outputs where that does not hold.
    var takesTimedStarts: Bool { !showsPictureElsewhere }

    init(player: AVPlayer? = nil) {
        showsPictureElsewhere = player?.isExternalPlaybackActive == true
        name = "none"
    }

    #if os(iOS) || os(tvOS)
    init(player: AVPlayer?, ports: [AVAudioSession.Port]) {
        showsPictureElsewhere = player?.isExternalPlaybackActive == true
        name = ports.first.map(Self.name) ?? "none"
    }

    private static func name(_ port: AVAudioSession.Port) -> String {
        switch port {
        case .HDMI: "hdmi"
        case .builtInSpeaker, .builtInReceiver: "speaker"
        case .airPlay: "airplay"
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: "bluetooth"
        case .headphones: "headphones"
        case .usbAudio: "usb"
        default: "other"
        }
    }

    /// Whether playback stops once the sound can no longer go to `ports`. A
    /// TV's HDMI output also goes and comes back as the display changes mode.
    static func pauses(withoutPorts ports: [AVAudioSession.Port]) -> Bool {
        ports.contains { ![.HDMI, .builtInSpeaker, .builtInReceiver].contains($0) }
    }
    #endif
}

/// Exact transport for screens that play together: where playback is this
/// instant, and starting a given frame at a given instant.
extension AetherPlaybackController {
    struct SyncReading {
        /// Position on the source's timeline.
        let position: Double
        /// When, on the host clock.
        let host: Double
        let isRolling: Bool
    }

    static var hostNow: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// Nil while no position can be trusted.
    var syncReading: SyncReading? {
        guard let timeline = activeSpec?.timeline, let clock = syncClock else { return nil }
        // Parked, the engine does not publish, and both clocks stand still.
        if !clock.isRolling { syncClockTicked(engine.clock.currentTime) }
        guard let offset = itemClock.offset else { return nil }
        let host = Self.hostNow
        return SyncReading(position: timeline.sourcePosition(forPlayerTime: clock.time + offset), host: host,
                           isRolling: clock.isRolling)
    }

    /// The clock that drives the picture: AVPlayer's, or that of the engine's
    /// own renderer.
    private var syncClock: (time: Double, isRolling: Bool)? {
        if let player = engine.currentAVPlayer {
            let time = player.currentTime().seconds
            return time.isFinite ? (time, player.rate != 0 && player.timeControlStatus == .playing) : nil
        }
        guard let timebase = engine.softwarePresentationTimebase else { return nil }
        let time = CMTimebaseGetTime(timebase).seconds
        return time.isFinite ? (time, CMTimebaseGetRate(timebase) > 0) : nil
    }

    /// Called as the engine publishes its position.
    func syncClockTicked(_ published: Double) {
        guard engine.playbackPhase == .playing || engine.playbackPhase == .paused, unlandedSeekID == nil,
              let clock = syncClock else { return }
        // Not every interruption says that it ended.
        if clock.isRolling { isInterrupted = false }
        itemClock.tick(published: published, item: clock.time)
    }

    /// The positions playback can start from without a seek.
    var syncOnHand: ClosedRange<Double>? {
        guard let reading = syncReading, let timeline = activeSpec?.timeline else { return nil }
        guard !syncStartsOnlyParkedFrame, let item = engine.currentAVPlayer?.currentItem, let offset = itemClock.offset else {
            return reading.position - 0.002...reading.position + 0.002
        }
        let now = item.currentTime().seconds
        guard let loaded = item.loadedTimeRanges.map(\.timeRangeValue).first(where: {
            $0.start.seconds <= now + 0.1 && $0.end.seconds >= now
        }) else { return reading.position...reading.position }
        // It takes a time further back, and then plays on from where it was.
        let lower = timeline.sourcePosition(forPlayerTime: max(loaded.start.seconds, now - 0.2) + offset)
        let upper = timeline.sourcePosition(forPlayerTime: loaded.end.seconds + offset) - 1
        return min(lower, reading.position)...max(upper, reading.position)
    }

    /// How far a seek gets on what the engine has loaded. AVPlayer itself
    /// holds only the next few seconds of that.
    var syncCachedTo: Double? {
        activeSpec?.timeline.sourcePosition(forPlayerTime: engine.bufferedPosition)
    }

    /// AVPlayer starts any loaded frame at a given moment. The engine's own
    /// renderer only knows Play. So does AVPlayer while another device shows
    /// the picture.
    var syncStartsOnlyParkedFrame: Bool {
        engine.currentAVPlayer == nil || !syncOutput.takesTimedStarts || !timedStarts.isTrusted
    }

    /// From Play to the first frame that moves.
    private var playDelay: Double {
        get { engine.currentAVPlayer == nil ? rendererPlayDelay : playerPlayDelay }
        set { if engine.currentAVPlayer == nil { rendererPlayDelay = newValue } else { playerPlayDelay = newValue } }
    }

    /// How far ahead ``start(at:host:)`` has to be asked for.
    var syncLead: Double { syncStartsOnlyParkedFrame ? playDelay + 0.08 : 0.2 }

    /// Whether a parked player starts when it is told to. AVPlayer first
    /// fills its pipeline, once per stop; without that the first start after
    /// a seek runs late.
    func syncPrepared() -> Bool {
        guard hasCommittedActiveLoad, engine.isSessionReady, unlandedSeekID == nil,
              engine.playbackPhase == .playing || engine.playbackPhase == .paused else { return false }
        guard let player = engine.currentAVPlayer else {
            // Its seek ends before the frame is there, and moves onto that.
            guard let clock = syncClock, !clock.isRolling else { return true }
            if clock.time != rendererStop?.time { rendererStop = (clock.time, Self.hostNow) }
            return Self.hostNow - (rendererStop?.since ?? 0) >= 0.35
        }
        guard player.rate == 0 else { return true }
        // Playing, this is a stall that ends by itself.
        guard engine.state != .playing || !player.automaticallyWaitsToMinimizeStalling else { return false }
        guard player.status == .readyToPlay, let item = player.currentItem, item.status == .readyToPlay else { return false }
        let stop = SyncStop(item: ObjectIdentifier(item), time: item.currentTime())
        if stop == preparedStop { return isStopPrepared }
        preparedStop = stop
        isStopPrepared = false
        player.automaticallyWaitsToMinimizeStalling = false
        player.preroll(atRate: 1) { [weak self] _ in
            Task { @MainActor in if self?.preparedStop == stop { self?.isStopPrepared = true } }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if self?.preparedStop == stop { self?.isStopPrepared = true }
        }
        return false
    }

    /// Starts `position` when the host clock reads `host`. A playing player
    /// stops first, for as long as the start is away.
    func start(at position: Double, host: Double) {
        // A call holds playback back. Play waits for its end.
        guard hasCommittedActiveLoad, let timeline = activeSpec?.timeline, let offset = itemClock.offset, !isInterrupted else {
            play()
            return goOnAfterInterruption()
        }
        let intent = beginSyncTransport()
        let isTimed = !syncStartsOnlyParkedFrame, player = engine.currentAVPlayer, delay = playDelay
        player?.automaticallyWaitsToMinimizeStalling = false
        if let player, isTimed {
            // It ignores a new time while it plays.
            if player.rate != 0 { player.pause() }
            player.setRate(1, time: CMTime(seconds: timeline.playerPosition(forSourceTime: position) - offset, preferredTimescale: 90_000),
                           atHostTime: CMTime(seconds: host, preferredTimescale: 1_000_000_000))
        } else {
            engine.pause()
        }
        Task { [weak self, weak player] in
            @MainActor func at(_ moment: Double) async -> AetherPlaybackController? {
                let wait = moment - Self.hostNow
                if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .zero) }
                guard let self, self.isCurrentTransport(intent), player === self.engine.currentAVPlayer else { return nil }
                return self
            }
            if !isTimed { await at(host - delay)?.engine.play() }
            guard let started = await at(host + 0.15) else { return }
            started.settleStart(gap: started.syncGap(to: position, host: host), isTimed: isTimed)
            // What a Play was early by is delay it did not need.
            guard !isTimed, let playing = await at(host + 0.35),
                  let early = playing.syncGap(to: position, host: host), abs(early) < 0.5 else { return }
            playing.playDelay = min(1, max(0, delay - early))
        }
    }

    /// A moment after a start: playback goes on like any other from here.
    private func settleStart(gap: Double?, isTimed: Bool) {
        var path = "play"
        if isTimed {
            path = gap == nil ? "fallback" : "timed"
            timedStarts.record(gap: gap)
            // The engine did not see that as a Play, and would settle the next
            // seek paused. If the picture stands still, this starts it.
            engine.play()
        }
        waitForBuffer()
        let milliseconds = gap.map { String(Int(($0 * 1_000).rounded())) } ?? "none", output = syncOutput
        Self.syncLog.notice("""
        start path=\(path, privacy: .public) gap_ms=\(milliseconds, privacy: .public) \
        airplay=\(output.showsPictureElsewhere, privacy: .public) output=\(output.name, privacy: .public)
        """)
    }

    /// How far playback is ahead of a start at `position` when the host clock
    /// read `host`. Nil while the picture stands still.
    private func syncGap(to position: Double, host: Double) -> Double? {
        guard let reading = syncReading, reading.isRolling else { return nil }
        return (reading.position - reading.host) - (position - host)
    }

    static let syncLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo", category: "RemoteSync")

    /// A timed start needs AVPlayer not to wait for media. Any other playback
    /// needs the opposite: without waiting it stops for good at an empty
    /// buffer, such as after a seek.
    func waitForBuffer() { engine.currentAVPlayer?.automaticallyWaitsToMinimizeStalling = true }

    struct SyncStop: Equatable {
        let item: ObjectIdentifier
        let time: CMTime
    }
}
