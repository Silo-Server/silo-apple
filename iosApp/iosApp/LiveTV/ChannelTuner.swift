import Foundation

/// A tune that answered `on_air`, with the fields that answer always carries.
struct LiveTVOnAir: Equatable, Sendable {
    let fileId: Int
    /// The catalog item the file belongs to.
    let mediaItemId: String
    let startPositionSeconds: Double
    let slotEndAt: Date
    let program: LiveTVProgram
    let lineupRevision: String
    /// This device's clock when the answer arrived.
    let receivedAt: Date
    /// Server time minus this device's clock at that moment.
    let clockOffset: TimeInterval
    /// The version that plays, once chosen.
    var playing: Version?

    struct Version: Equatable {
        let fileId: Int
        /// 0 when unknown.
        let length: Double
        /// How much further into it the channel is than into the tuned file.
        let offset: Double
    }

    /// Seconds into the playing version where the channel is at `now` on this
    /// device's clock: the tuned position plus the time since the answer
    /// arrived.
    func livePosition(at now: Date) -> Double {
        max(0, scheduledPosition(at: now) + (playing?.offset ?? 0))
    }

    private func scheduledPosition(at now: Date) -> Double {
        startPositionSeconds + max(0, now.timeIntervalSince(receivedAt))
    }

    /// `version` plays now. Every version ends with the slot, as the server
    /// starts them, so one of another length is at another position. A shorter
    /// one that isn't due yet starts at once, and stays that far ahead.
    mutating func play(_ version: FileVersion, of versions: [FileVersion], at now: Date) {
        guard version.fileId != playing?.fileId else { return }
        let from = playing?.length ?? versions.first { $0.fileId == fileId }?.duration ?? 0
        let to = version.duration ?? 0
        let offset = (playing?.offset ?? 0) + (from > 0 && to > 0 ? to - from : 0)
        playing = Version(fileId: version.fileId, length: to, offset: max(offset, -scheduledPosition(at: now)))
    }

    /// When the tuned slot is over, on this device's clock.
    var slotEndsOnDevice: Date { slotEndAt.addingTimeInterval(-clockOffset) }

    init?(answer: LiveTVTune, receivedAt: Date) {
        guard answer.status == "on_air",
              let rawFileId = answer.fileId, let fileId = Int(rawFileId), fileId > 0,
              let mediaItemId = answer.mediaItemId, !mediaItemId.isEmpty,
              let program = answer.program,
              let slotEndAt = answer.slotEndAt else { return nil }
        self.fileId = fileId
        self.mediaItemId = mediaItemId
        self.startPositionSeconds = max(0, answer.startPositionSeconds ?? 0)
        self.slotEndAt = slotEndAt
        self.program = program
        self.lineupRevision = answer.lineupRevision
        self.receivedAt = receivedAt
        self.clockOffset = answer.serverTime.timeIntervalSince(receivedAt)
    }
}

enum ChannelTunerState: Equatable {
    enum Unavailable: Equatable {
        case noProgram
        /// The file ended before its slot did.
        case between
    }

    case tuning(channelId: String)
    /// `playKey` names one play of one program. It changes exactly when the
    /// player must start a new play, and the player hands it back with
    /// ``ChannelTuner/programEnded(playKey:)``.
    case onAir(channelId: String, tune: LiveTVOnAir, playKey: String)
    case unavailable(channelId: String, reason: Unavailable, retryAt: Date)
    /// The channel is not in the profile's lineup.
    case notFound(channelId: String)
    case error(channelId: String, retryAt: Date)

    var channelId: String {
        switch self {
        case .tuning(let id), .notFound(let id): return id
        case .onAir(let id, _, _), .unavailable(let id, _, _), .error(let id, _): return id
        }
    }

    var playKey: String? {
        if case .onAir(_, _, let playKey) = self { return playKey }
        return nil
    }

    var onAir: LiveTVOnAir? {
        if case .onAir(_, let tune, _) = self { return tune }
        return nil
    }
}

/// Keeps one channel tuned. It holds no player and no view state.
///
/// One program follows another through one path. The end of a slot and the
/// end of a file both lead to the same tune, asked once: at most one tune is
/// in flight, an answer is applied only by the channel it was asked for, and a
/// file's end counts only for the play it came from (`playKey`). So a late
/// end from the program before, or a late answer for the channel before,
/// changes nothing.
///
/// - The slot ends: tune. A new program gets a new `playKey`.
/// - The file ends before its slot: nothing plays (`between`) until the slot
///   ends, then the same tune.
/// - The schedule may have changed, the app came back, the network came back:
///   tune again. An answer that names the program already playing keeps its
///   `playKey`, so the player and the viewer's position are left alone.
@MainActor
final class ChannelTuner {
    /// Asks the server what is on `channelId` and answers once, on the main
    /// actor. A caller that stopped waiting ignores the answer.
    typealias Tune = (_ channelId: String, _ answer: @escaping @MainActor (Result<LiveTVTune, Error>) -> Void) -> Void

    // The tune after a slot ends waits this long past the boundary, so the
    // server's clock has crossed it too.
    static let slotEndSlack: TimeInterval = 0.4
    // A tune that still names a slot this device thinks is over (the clocks
    // disagree by more than the slack) is asked again no sooner than this.
    static let minimumRetune: TimeInterval = 1
    static let errorRetry: [TimeInterval] = [2, 5, 15, 30, 60]
    // A due time is checked against the wall clock at least this often.
    static let timerTick: TimeInterval = 30
    // Schedule events that arrive within this long are answered by one tune.
    static let eventSettle: TimeInterval = 1.5
    // A file that ends this close to the end of its slot is the ordinary case
    // of a slot as long as its file, or of a version a little shorter:
    // the picture holds its last frame until the next program, instead of a
    // "nothing playing" card for a moment.
    static let betweenGrace = DetailVersionSelection.slotLengthToleranceSeconds + slotEndSlack

    /// The play the tuner last handed to the player.
    private struct Broadcast {
        let programId: String
        let fileId: Int
        let playKey: String
        /// The player reached the end of this play's file.
        var ended = false
    }

    private let tune: Tune
    private let isNotFound: (Error) -> Bool
    private let scheduler: LiveTVScheduler
    private let onState: @MainActor (ChannelTunerState) -> Void

    private(set) var state: ChannelTunerState?
    private var broadcast: Broadcast?
    /// A tune is in flight.
    private var asking = false
    /// Ask once more when the tune in flight lands: something changed after it left.
    private var askAgain = false
    private var timer: LiveTVTimer?
    private var dueAt: Date?
    private var eventTimer: LiveTVTimer?
    private var errorCount = 0
    private var playCount = 0
    /// Bumped by `start` and `stop`; an answer from before it is dropped.
    private var generation = 0

    init(
        tune: @escaping Tune,
        isNotFound: @escaping (Error) -> Bool,
        scheduler: LiveTVScheduler,
        onState: @escaping @MainActor (ChannelTunerState) -> Void
    ) {
        self.tune = tune
        self.isNotFound = isNotFound
        self.scheduler = scheduler
        self.onState = onState
    }

    /// Tunes `channelId`, dropping whatever was tuned before.
    func start(channelId: String) {
        reset()
        setState(.tuning(channelId: channelId))
        ask()
    }

    func stop() {
        reset()
        state = nil
    }

    /// Checks the channel again: the app is in front again, the network is
    /// back. Also catches a slot that ended while timers were not running.
    func verify() {
        guard let state else { return }
        if case .notFound = state { return }
        ask()
    }

    /// The schedule may have changed. Events that arrive close together are
    /// answered by one tune, and none of them cuts a tune in flight short.
    ///
    /// A schedule rebuild keeps the slots that already started, the one on
    /// air included, so while a program plays its answer cannot differ and
    /// nothing is asked: the tune at the end of the slot finds what follows.
    /// A change to the lineup can take the channel itself away and is always
    /// asked about.
    func scheduleMayHaveChanged(lineupChanged: Bool) {
        guard let state else { return }
        if case .notFound = state { return }
        if isPlaying, !lineupChanged { return }
        guard eventTimer == nil else { return }
        // The tune at the end of the slot is about to ask anyway.
        if let dueAt, dueAt.timeIntervalSince(scheduler.now) <= Self.eventSettle { return }
        eventTimer = scheduler.schedule(after: Self.eventSettle) { [weak self] in
            guard let self else { return }
            self.eventTimer = nil
            if self.asking {
                self.askAgain = true
            } else {
                self.ask()
            }
        }
    }

    /// The player reached the end of the file of the play named `playKey`.
    func programEnded(playKey: String) {
        // An end that outlived its program says nothing about this one.
        guard case .onAir(let channelId, let tune, _) = state,
              var current = broadcast, current.playKey == playKey, !current.ended else { return }
        current.ended = true
        broadcast = current
        // The tune in flight decides what follows.
        if asking { return }
        let slotEnds = Self.slotEnds(tune)
        let now = scheduler.now
        if now >= slotEnds {
            ask()
            return
        }
        // The tune already due at the end of the slot is moments away.
        if slotEnds.timeIntervalSince(now) <= Self.betweenGrace { return }
        // The file is shorter than its slot. The tune already due at the
        // slot's end brings the next program.
        setState(.unavailable(channelId: channelId, reason: .between, retryAt: slotEnds))
        schedule(at: slotEnds)
    }

    // MARK: Internals

    /// A program is on screen and its file has not ended.
    private var isPlaying: Bool {
        guard case .onAir = state, let broadcast else { return false }
        return !broadcast.ended
    }

    /// When the tuned slot is over, on this device's clock, with the slack added.
    private static func slotEnds(_ tune: LiveTVOnAir) -> Date {
        tune.slotEndsOnDevice.addingTimeInterval(slotEndSlack)
    }

    private func reset() {
        generation &+= 1
        asking = false
        askAgain = false
        broadcast = nil
        errorCount = 0
        clearTimer()
        eventTimer?.cancel()
        eventTimer = nil
    }

    private func setState(_ next: ChannelTunerState) {
        state = next
        onState(next)
    }

    private func clearTimer() {
        timer?.cancel()
        timer = nil
        dueAt = nil
    }

    /// Asks again at `date` on this device's clock, however long the device
    /// sleeps before then.
    private func schedule(at date: Date) {
        clearTimer()
        dueAt = date
        armTimer()
    }

    private func armTimer() {
        guard let dueAt else { return }
        let delay = min(Self.timerTick, max(0, dueAt.timeIntervalSince(scheduler.now)))
        timer = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            self.timer = nil
            if self.scheduler.now < dueAt {
                self.armTimer()
            } else {
                self.ask()
            }
        }
    }

    /// Sends one tune, unless one is already on its way.
    private func ask() {
        guard let state, !asking else { return }
        if case .notFound = state { return }
        asking = true
        clearTimer()
        let channelId = state.channelId
        let asked = generation
        tune(channelId) { [weak self] result in
            guard let self, asked == self.generation else { return }
            self.asking = false
            switch result {
            case .success(let answer): self.apply(answer, channelId: channelId)
            case .failure(let error): self.apply(error, channelId: channelId)
            }
            if self.askAgain {
                self.askAgain = false
                self.ask()
            }
        }
    }

    private func apply(_ error: Error, channelId: String) {
        if isNotFound(error) {
            broadcast = nil
            askAgain = false
            eventTimer?.cancel()
            eventTimer = nil
            setState(.notFound(channelId: channelId))
            return
        }
        let delay = Self.errorRetry[min(errorCount, Self.errorRetry.count - 1)]
        errorCount += 1
        let retryAt = scheduler.now.addingTimeInterval(delay)
        // A failed re-tune leaves a program that is still playing alone: the
        // stream carries its own authorization and the next tune decides.
        if !isPlaying {
            setState(.error(channelId: channelId, retryAt: retryAt))
        }
        schedule(at: retryAt)
    }

    private func apply(_ answer: LiveTVTune, channelId: String) {
        errorCount = 0
        let now = scheduler.now
        guard let tune = LiveTVOnAir(answer: answer, receivedAt: now) else {
            let seconds = min(300, max(1, answer.retryAfterSeconds ?? 300))
            let retryAt = now.addingTimeInterval(TimeInterval(seconds))
            broadcast = nil
            setState(.unavailable(channelId: channelId, reason: .noProgram, retryAt: retryAt))
            schedule(at: retryAt)
            return
        }

        let nextAskAt = max(Self.slotEnds(tune), now.addingTimeInterval(Self.minimumRetune))
        let sameBroadcast = broadcast.map { $0.programId == tune.program.id && $0.fileId == tune.fileId } ?? false
        if let broadcast, sameBroadcast, broadcast.ended {
            // The file is over and the schedule still names it: nothing plays
            // until the slot ends.
            setState(.unavailable(channelId: channelId, reason: .between, retryAt: nextAskAt))
            schedule(at: nextAskAt)
            return
        }
        let playKey: String
        if let broadcast, sameBroadcast {
            playKey = broadcast.playKey
        } else {
            playCount += 1
            playKey = "tv:\(channelId):\(tune.program.id):\(playCount)"
            broadcast = Broadcast(programId: tune.program.id, fileId: tune.fileId, playKey: playKey)
        }
        setState(.onAir(channelId: channelId, tune: tune, playKey: playKey))
        schedule(at: nextAskAt)
    }
}
