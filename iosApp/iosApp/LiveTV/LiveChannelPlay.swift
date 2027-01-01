import Foundation

/// One play of one program of a channel, as the player is handed it.
struct LiveChannelPlay: Equatable {
    /// Names this play. The player hands it back when the file ends or the
    /// start fails, so an event of an earlier play is told apart.
    let playKey: String
    let channel: LiveTVChannel
    /// The catalog item the slot plays.
    let contentId: String
    var tune: LiveTVOnAir

    var program: LiveTVProgram { tune.program }

    /// Whether the same start may work in a moment. A refusal (the file or
    /// item is gone, the server will not adapt it, a terminal answer that
    /// says not to retry) fails the same way until the schedule moves on.
    static func isTransientStartFailure(_ error: Error) -> Bool {
        if let failure = error as? PlaybackV3TerminalFailure { return failure.retryable }
        if case APIError.httpError(statusCode: 404) = error { return false }
        if case APIv2Error.problem(let problem) = error {
            return problem.status != 404 && problem.identifier != "adaptation_unavailable"
        }
        if case APIv2Error.httpStatus(404) = error { return false }
        return true
    }

    /// The account plays, or converts, as many streams as it may.
    static func isStreamLimit(_ error: Error) -> Bool {
        guard let failure = error as? PlaybackV3TerminalFailure else { return false }
        return ["stream_limit_reached", "transcode_limit_reached"].contains(failure.reason)
    }

    /// Whether a stream that reported its end at `position` stopped short of
    /// its file's end: a lost source, not the program finishing. An unknown
    /// duration leaves the end as it was reported.
    static func endedEarly(position: Double, duration: Double) -> Bool {
        PlaybackReconnectPolicy.isBeforeNaturalEnd(position: position, duration: duration)
    }
}

/// Decides when a channel's card gives way to its picture. A picture can be
/// ready seconds before it moves: a TV that changes its picture rate holds it
/// for as long. Without the card that looks like a channel that froze.
struct LiveChannelPicture {
    /// How long a picture that does not move can stay behind the card.
    static let limit: TimeInterval = 10

    private(set) var isShown = false
    private var clock = PlayingClockAdvance()

    /// Takes the player's current facts: whether this play has a picture,
    /// whether it reports playing, and its clock. The clock tells, not the
    /// picture, since a channel can show a still one of its own.
    mutating func note(hasPicture: Bool, playing: Bool, clock seconds: Double, paused: Bool) {
        guard !isShown, hasPicture else { return }
        clock.note(playing: playing, clock: seconds)
        // A paused picture stands because the viewer wants it to.
        isShown = clock.hasMoved || paused
    }

    mutating func limitReached() {
        isShown = true
    }
}

/// What a channel does about a stream that is not there to play: the system
/// tears a paused stream down after a short while in the background.
enum LiveChannelRestore {
    /// Where to start the play on screen again when its tune answered, or
    /// nil to leave it alone. Only a stream that was torn down is restarted;
    /// a start or reconnect on its way, or a file that already ended, is not.
    static func restartPosition(
        transportTornDown: Bool, loadInFlight: Bool, fileEnded: Bool, position: Double
    ) -> Double? {
        guard transportTornDown, !loadInFlight, !fileEnded else { return nil }
        return position.isFinite ? max(0, position) : 0
    }

    enum GoLive: Equatable {
        /// The stream is ready: seek to the live point.
        case seek(Double)
        /// No stream to seek in: start the play again at the live point.
        case restart
        /// The file has nothing more to show.
        case nothing
    }

    /// What "Go to live" does. A file that ended at its natural end has
    /// nothing more to show, and neither has a version shorter than its slot
    /// once the channel is past it; the next program is the tuner's to start.
    static func goLive(
        livePosition: Double, duration: Double, transportReady: Bool, fileEnded: Bool
    ) -> GoLive {
        if duration > 0, livePosition >= duration { return .nothing }
        if transportReady, !fileEnded { return .seek(livePosition) }
        if fileEnded, !LiveChannelPlay.endedEarly(position: livePosition, duration: duration) { return .nothing }
        return .restart
    }
}

/// What a channel's playback start needs from its tune.
struct LiveChannelStart: Equatable, Sendable {
    var tune: LiveTVOnAir
    /// The start names no position of its own: it begins where the channel
    /// is. False for a reload that keeps the viewer's place (a reconnect, a
    /// seek that needs a new stream), which may be behind the channel.
    let followsLivePoint: Bool

    /// The position to start at, computed when the request is built: the
    /// tuned position plus the time since the tune answered. A reload keeps
    /// its own position, never past where the channel is.
    func startPosition(requested: Double?, at now: Date) -> Double {
        let live = tune.livePosition(at: now)
        guard !followsLivePoint, let requested, requested.isFinite, requested >= 0 else { return live }
        return min(requested, live)
    }
}

/// Where a seek on a channel may land.
enum LiveChannelSeek {
    /// `target` kept at or before the point the channel has reached.
    static func clamp(_ target: Double, tune: LiveTVOnAir?, now: Date) -> Double {
        guard let tune else { return target }
        return min(target, tune.livePosition(at: now))
    }

    /// Further behind the channel than this reads as "paused or rewound",
    /// not as the second or two a stream needs to start.
    static let behindLiveSeconds: Double = 20

    static func isBehindLive(position: Double, tune: LiveTVOnAir, now: Date) -> Bool {
        tune.livePosition(at: now) - position > behindLiveSeconds
    }

    /// Whether a skip forward has somewhere to go. A stream that just started
    /// is a few seconds late by itself, and one skip back is more than that.
    static func canSkipForward(position: Double, tune: LiveTVOnAir, now: Date) -> Bool {
        tune.livePosition(at: now) - position > LiveTVRewind.behindLive
    }
}
