import Foundation

/// The part of a live channel a viewer can move through, on the player's own
/// time line, in seconds.
struct LiveTVRewind: Equatable {
    /// The oldest moment the channel still has.
    var start: Double
    /// Where the viewer would be had they not paused or rewound. The end of
    /// the playlist does not say it: an uneven source moves that in jumps.
    var live: Double
    var position: Double
    /// How much the server keeps for this viewer.
    var length: Double

    /// How close to ``start`` the viewer can go.
    var room: Double = Self.margin

    /// Room to load the first segment before the server drops it.
    static let margin: Double = 10
    /// Less than this is not worth a "Go to live".
    static let behindLive: Double = 5

    var earliest: Double { min(live, start + room) }

    /// The room on what this device keeps for itself: none until it is full, for
    /// nothing is dropped before. Then the oldest goes as new comes. A lack of
    /// space can begin that sooner, with the first seconds already `dropped`.
    static func room(kept: Double, of length: Double, dropped: Double = 0) -> Double {
        let most = min(margin, length / 2)
        return min(most, max(0, most - (length - kept), dropped))
    }

    var behind: Double { max(0, live - position) }
    var isBehind: Bool { behind > Self.behindLive }

    /// Whether what was on screen has left the window after a pause.
    func isLost(after pause: TimeInterval) -> Bool { behind + pause > length }

    func clamped(_ seconds: Double) -> Double { min(max(seconds, earliest), live) }
}

#if os(tvOS)
/// A moment picked with the remote before the channel goes there.
struct LiveTVScrub: Equatable {
    /// On the time line of ``LiveTVRewind``. It stays put while live moves on.
    private(set) var target: Double
    /// Select opened the bar, or a hold runs along it: only Select goes there.
    /// Otherwise the last of a few clicks does, a moment later.
    var waitsForSelect = false
    /// A held Left or Right runs on until Select. More clicks change its speed.
    private(set) var speed = 0

    init(at target: Double) { self.target = target }

    mutating func move(by seconds: Double, in rewind: LiveTVRewind) {
        target = rewind.clamped(target + seconds)
    }

    mutating func run(_ direction: Int) {
        waitsForSelect = true
        speed = direction
    }

    mutating func changeSpeed(by change: Int) {
        let speeds = PlayerViewModel.seekRates
        guard let index = speeds.firstIndex(of: speed) else { return }
        speed = speeds[min(max(index + change, 0), speeds.count - 1)]
    }

    /// Where Select goes. The very end is live, wherever that is by then.
    func destination(in rewind: LiveTVRewind) -> Double {
        rewind.live - target <= LiveTVRewind.behindLive ? .infinity : target
    }
}

/// What the player's timeline covers: the program that is on. A viewer who went
/// back past its start still finds their place, and a channel with no listing
/// shows what can be rewound through.
struct LiveTVSpan: Equatable {
    let start: Double
    let end: Double

    /// With a place picked before all that, the bar goes back to the oldest
    /// moment, so that the place can be seen to move.
    init(_ rewind: LiveTVRewind, program: (start: Date, end: Date)?, now: Date, target: Double? = nil) {
        guard let program, program.end > now, program.start <= now else {
            start = rewind.start
            end = max(rewind.live, rewind.start + 1)
            return
        }
        let begin = min(rewind.live - now.timeIntervalSince(program.start), rewind.position)
        start = target.map { $0 < begin } == true ? min(begin, rewind.earliest) : begin
        end = rewind.live + program.end.timeIntervalSince(now)
    }

    func fraction(_ position: Double) -> Double {
        min(1, max(0, (position - start) / max(1, end - start)))
    }
}

/// Moves through a live channel with the remote, from the timeline or over the
/// bare picture.
@MainActor
@Observable
final class LiveTVScrubber {
    private(set) var scrub: LiveTVScrub?
    @ObservationIgnored private let stream: LiveTVStreamPlayer
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var lastClick: ContinuousClock.Instant?
    /// Where the last seek of a few quick clicks went. The picture can still
    /// tell its old place when the next one comes.
    @ObservationIgnored private var sought: Double?

    init(stream: LiveTVStreamPlayer) { self.stream = stream }

    /// Only Select or Back leads on from here. Kept on its own: the place moves
    /// many times a second, and the player's view only wants to know this.
    private(set) var waitsForSelect = false
    var isRunning: Bool { (scrub?.speed ?? 0) != 0 }
    var canSeek: Bool { stream.canSeek }

    /// Goes on from the place already picked, or from the picture.
    private func change(from start: Double? = nil, _ edit: (inout LiveTVScrub, LiveTVRewind) -> Void) {
        guard stream.phase == .playing, canSeek, let rewind = stream.rewind else { return }
        var next = scrub ?? LiveTVScrub(at: start ?? rewind.position)
        edit(&next, rewind)
        guard next != scrub else { return }
        set(next)
        follow()
    }

    private func set(_ next: LiveTVScrub?) {
        if scrub != next { scrub = next }
        let waits = next?.waitsForSelect == true
        if waitsForSelect != waits { waitsForSelect = waits }
    }

    /// As in the film player, the first of a few quick clicks goes at once and
    /// the rest make one more seek together.
    func click(_ direction: TVPressCaptureView.ArrowDirection, at now: ContinuousClock.Instant = .now) {
        let pair = SeekIntervalPreferences.shared.pair(for: .videoPlayer)
        let isFirst = scrub == nil && lastClick.map { $0.duration(to: now) >= PlayerViewModel.skipDebounce } != false
        lastClick = now
        if isFirst {
            let seconds = direction == .left ? -Double(pair.backward) : Double(pair.forward)
            sought = stream.rewind.map { $0.clamped($0.position + seconds) }
            return stream.skip(by: seconds)
        }
        change(from: sought) { scrub, rewind in
            if scrub.speed != 0 {
                scrub.changeSpeed(by: direction == .left ? -1 : 1)
            } else {
                scrub.move(by: direction == .left ? -Double(pair.backward) : Double(pair.forward), in: rewind)
            }
        }
    }

    func run(_ direction: TVPressCaptureView.ArrowDirection) {
        change { scrub, _ in scrub.run(direction == .left ? -1 : 1) }
    }

    func move(byShare share: Double) {
        change { scrub, rewind in scrub.move(by: share * (rewind.live - rewind.start), in: rewind) }
    }

    func select() {
        if scrub != nil { commit() } else { change { scrub, _ in scrub.waitsForSelect = true } }
    }

    func commit() {
        guard let scrub else { return }
        cancel()
        guard stream.phase == .playing, canSeek, let rewind = stream.rewind else { return }
        let destination = scrub.destination(in: rewind)
        sought = rewind.clamped(destination)
        stream.seek(to: destination)
    }

    /// A few quick clicks that still wait for another go now. A place that waits
    /// for Select stays.
    func settle() {
        if scrub != nil, !waitsForSelect { commit() }
    }

    func cancel() {
        following?.cancel()
        sought = nil
        set(nil)
    }

    /// Starts again with every change, so clicks in a row make one seek.
    private func follow() {
        following?.cancel()
        guard let scrub, scrub.speed != 0 || !scrub.waitsForSelect else { return }
        following = Task { [weak self] in
            try? await Task.sleep(for: scrub.speed == 0 ? PlayerViewModel.skipDebounce : .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            if scrub.speed == 0 { commit() } else { change { $0.move(by: 2 * Double($0.speed), in: $1) } }
            // At either end nothing changes any more, and live moves on.
            if scrub.speed != 0, self.scrub == scrub { follow() }
        }
    }
}
#endif
