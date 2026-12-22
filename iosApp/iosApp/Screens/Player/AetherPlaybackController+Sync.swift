import AetherEngine
import AVFoundation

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
        itemClock.tick(published: published, item: clock.time)
    }

    /// The positions playback can start from without a seek. The engine's own
    /// renderer starts only the frame it is parked on.
    var syncOnHand: ClosedRange<Double>? {
        guard let reading = syncReading, let timeline = activeSpec?.timeline else { return nil }
        guard let item = engine.currentAVPlayer?.currentItem, let offset = itemClock.offset else {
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

    /// AVPlayer starts any frame that is loaded.
    var syncStartsOnlyParkedFrame: Bool { engine.currentAVPlayer == nil }

    /// How far ahead ``start(at:host:)`` has to be asked for.
    var syncLead: Double { engine.currentAVPlayer == nil ? rendererStartDelay + 0.08 : 0.2 }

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
        guard let timeline = activeSpec?.timeline, let offset = itemClock.offset else { return play() }
        let intent = beginSyncTransport()
        guard let player = engine.currentAVPlayer else {
            engine.pause()
            let delay = rendererStartDelay
            Task { [weak self] in
                let wait = host - delay - Self.hostNow
                if wait > 0 { try? await Task.sleep(for: .seconds(wait), tolerance: .zero) }
                guard let self, self.isCurrentTransport(intent) else { return }
                self.engine.play()
                try? await Task.sleep(for: .seconds(delay + 0.35))
                guard self.isCurrentTransport(intent), let reading = self.syncReading, reading.isRolling else { return }
                // What it was early by is delay it did not need.
                let early = (reading.position - reading.host) - (position - host)
                if abs(early) < 0.5 { self.rendererStartDelay = min(1, max(0, delay - early)) }
            }
            return
        }
        // It ignores a new time while it plays.
        player.automaticallyWaitsToMinimizeStalling = false
        if player.rate != 0 { player.pause() }
        player.setRate(1, time: CMTime(seconds: timeline.playerPosition(forSourceTime: position) - offset, preferredTimescale: 90_000),
                       atHostTime: CMTime(seconds: host, preferredTimescale: 1_000_000_000))
        Task { [weak self, weak player] in
            try? await Task.sleep(for: .seconds(max(0, host - Self.hostNow) + 0.1))
            guard let self, self.isCurrentTransport(intent), let player, player === self.engine.currentAVPlayer else { return }
            // The engine did not see this as a Play, and would settle the next
            // seek paused. A player that already plays takes no notice.
            self.engine.play()
            self.waitForBuffer()
        }
    }

    /// A timed start needs AVPlayer not to wait for media. Any other playback
    /// needs the opposite: without waiting it stops for good at an empty
    /// buffer, such as after a seek.
    func waitForBuffer() { engine.currentAVPlayer?.automaticallyWaitsToMinimizeStalling = true }

    /// Stops the picture without giving up the intent to play.
    func holdForSync() { engine.pause() }

    struct SyncStop: Equatable {
        let item: ObjectIdentifier
        let time: CMTime
    }
}
