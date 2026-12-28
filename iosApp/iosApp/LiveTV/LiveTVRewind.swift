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
    /// Half of a short window always stays in reach.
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
#endif
