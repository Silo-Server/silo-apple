import Foundation

/// The server's clock against this device's, from requests that are answered
/// right away.
///
/// The faster a trip, the less room for error. A screen that loads video has
/// slow ones, so a fast trip from minutes ago can be worth more: device clocks
/// move apart by milliseconds in that time.
struct SiloRemoteClock {
    /// This device's side of it, in seconds. Unlike the time of day, nobody
    /// can set this clock.
    static var now: Double { origin.duration(to: .now) / .seconds(1) }
    private static let origin = ContinuousClock.now

    private struct Sample {
        let offset: Double
        let trip: Double
        let at: Double
    }

    /// What two clocks may drift apart in a second.
    private static let skew = 0.00005
    private static let lifetime = 600.0
    /// An answer that took longer says too little about when it was given.
    private static let longestTrip = 3.0

    private var samples: [Sample] = []
    private var askedAt: Double?

    var isKnown: Bool { !samples.isEmpty }
    private(set) var offset = 0.0

    /// Nothing measured the clock for a while. A poll that waits does not. One
    /// answer is enough, however slow: asking again would not be faster.
    func isStale(at now: Double) -> Bool { askedAt.map { now - $0 > 120 } ?? true }

    /// - Parameter server: The server's clock while it answered.
    mutating func record(sent: Double, server: Double, received: Double) {
        askedAt = received
        let trip = max(0, received - sent)
        guard trip <= Self.longestTrip else { return }
        let sample = Sample(offset: server - (sent + received) / 2, trip: trip, at: received)
        func doubt(_ sample: Sample) -> Double { sample.trip / 2 + abs(received - sample.at) * Self.skew }
        // Neither can be wrong by more than half its trip. If they disagree by
        // more, the server's clock was set, or another server answers.
        if let best = samples.min(by: { doubt($0) < doubt($1) }),
           abs(sample.offset - best.offset) > doubt(sample) + doubt(best) + 0.05 {
            samples.removeAll()
        }
        samples.removeAll { received - $0.at > Self.lifetime }
        samples.append(sample)
        if samples.count > 40, let worst = samples.indices.max(by: { doubt(samples[$0]) < doubt(samples[$1]) }) {
            samples.remove(at: worst)
        }
        let best = samples.sorted { doubt($0) < doubt($1) }.prefix(3)
        offset = best.map(\.offset).reduce(0, +) / Double(best.count)
    }
}

/// Where another screen plays, as a line: its position minus the server's
/// clock, which stays the same for as long as it plays on.
struct SiloRemoteLine: Equatable {
    /// A report further off than this says that playback moved.
    static let jump = 0.05
    /// Reports that agree have to be this far apart. A leader that is still
    /// landing a seek, or stalling, is further behind in every one.
    static let apart = 0.2
    /// The server moves a report on as if the screen played, until it sends
    /// another. Only after this long is that as good as a second one.
    static let silence = 1.0
    /// One that loads only falls further behind. This much ahead of where it
    /// was, a leader plays, and its clock is unsteady.
    static let unsteady = 0.2

    /// What the newest report says. Reports are dated, so none is better.
    private(set) var offset: Double?
    /// Where playback last moved to, and when.
    private var reference = 0.0
    private var since = 0.0
    private var latest = 0.0
    private var isConfirmed = false
    /// Where a seek sent the leader. The server shows this like a report until
    /// the leader has answered. No leader gets there any sooner.
    private var planned: Double?

    /// - Returns: whether playback moved, so that the next report matters.
    @discardableResult
    mutating func add(_ offset: Double, at now: Double) -> Bool {
        guard offset.isFinite else { return false }
        let last = self.offset
        latest = now
        self.offset = offset
        let isAhead = last != nil && planned == nil && (0...Self.unsteady).contains(offset - reference) && now >= since + Self.apart
        let isFirstReport = planned.map { offset < $0 - 0.002 } ?? false
        if isFirstReport { planned = nil }
        guard let last, !isFirstReport, abs(offset - reference) <= Self.jump else {
            reference = offset
            since = now
            isConfirmed = isAhead
            return !isAhead
        }
        if planned == nil, abs(offset - last) > 0.000_01, now >= since + Self.apart { isConfirmed = true }
        return false
    }

    /// The leader plays on, so its line is worth a start.
    var isSteady: Bool { offset != nil && (isConfirmed || latest >= since + Self.silence) }

    mutating func reset(planned: Double? = nil) {
        self = SiloRemoteLine()
        self.planned = planned
    }
}

/// What a screen tells the others about where it is.
///
/// Followers take two different reports that agree for a leader that plays, and
/// cannot see when each was read. A leader that still loads must not send two of
/// them moments apart, so in that time it repeats the first.
struct SiloRemoteSamples {
    struct Sample: Equatable {
        let position: Double
        /// By the server's clock, in milliseconds.
        let at: Int64
        let isPlaying: Bool

        fileprivate var line: Double { position - Double(at) / 1_000 }
    }

    private var last: Sample?

    mutating func sent(_ sample: Sample) { last = sample }

    mutating func next(_ sample: Sample) -> Sample {
        if let last, last.isPlaying, sample.isPlaying, abs(sample.line - last.line) <= SiloRemoteLine.jump,
           abs(sample.at - last.at) < Int64(SiloRemoteLine.apart * 1_000) { return last }
        last = sample
        return sample
    }
}

/// Where a screen that joins others starts its film, so that they get there
/// as its first frame shows. Too near, it shows its picture out of step until
/// it has caught up. Too far, it stands on its first frame until they arrive.
struct SiloRemoteAim: Equatable, Sendable {
    /// How much of the film a player loads before its first frame, in seconds.
    static let firstLoad = 6.0
    /// Further ahead, a wrong guess costs more than being late.
    static let furthest = 10.0
    /// Its frame has to stand ready a moment before they get there.
    static let margin = 0.4

    /// Their position minus ``SiloRemoteClock/now``.
    let line: Double
    /// What this device takes for a start apart from the film itself.
    let setup: Double
    /// What the connection last carried, in kbit/s.
    let speed: Double?

    /// Where to start a film of `bitrate` kbit/s, asked for `now`.
    func position(bitrate: Double?, at now: Double) -> Double { line + now + ahead(bitrate) }

    /// What the setup really took, once `frame` shows. Nil if nobody can tell
    /// it from the film's own load.
    func setup(until frame: Double, bitrate: Double?, at now: Double) -> Double? {
        let load = loadTime(bitrate)
        return load > 0 ? line + now - frame + ahead(bitrate) - load : nil
    }

    private func ahead(_ bitrate: Double?) -> Double { min(Self.furthest, setup + loadTime(bitrate)) + Self.margin }

    /// How long the film's first seconds take to arrive.
    func loadTime(_ bitrate: Double?) -> Double {
        guard let bitrate, let speed, bitrate > 0, speed > 0 else { return 0 }
        return Self.firstLoad * bitrate / speed
    }
}

/// Keeps a screen on the leader's line.
///
/// A screen starts a chosen frame at a chosen instant, so being in step is a
/// matter of picking the pair. It parks a frame the leader has yet to reach
/// and starts it as the leader gets there. Running late, it starts further
/// along instead of seeking again, as long as that is loaded. If it is not,
/// it shows what it has, out of step, and jumps ahead once enough arrived. A
/// screen that has drifted stops for a fifth of a second and starts on the
/// line.
struct SiloRemoteFollowing {
    struct Screen: Equatable {
        var position: Double
        var isRolling: Bool
        /// Nothing is loading, so a start happens when it is told to.
        var isReady: Bool
        /// The positions it can start from without a seek.
        var onHand: ClosedRange<Double>
        /// How far a seek gets without loading. A player takes in only the next
        /// few seconds of what lies ready for it.
        var cachedTo = -Double.infinity
        /// A seek there loads nothing. It has to go on from there, too.
        func hasCached(_ target: Double) -> Bool { target >= position && target + 1 < cachedTo }
        /// How far ahead a start has to be asked for.
        var lead = 0.2
        /// It starts the frame it is parked on and no other, so it needs a
        /// seek for every correction. The engine's own renderer does.
        var isFixed = false
        /// Its speed now. A Pause, a seek or leaving the group ends a nudge.
        var rate = 1.0
    }

    enum Step: Equatable {
        case wait
        /// Start `position` when the server's clock reads `when`.
        case start(position: Double, when: Double)
        /// Stop, and park at this position.
        case park(Double)
        case rate(Double)
    }

    /// How far apart screens may be, wider after every correction that missed.
    static let tolerance: [Double] = [0.05, 0.1, 0.2, 0.4, 0.8]
    /// A second after a start the reports are at their best, and nobody has
    /// settled in yet. That is the moment for one finer correction.
    static let freshTolerance = 0.015
    /// A playing screen is ready to go on, so it stops for less.
    static let rollingLead = 0.12
    /// A start is asked for no sooner than this, on the newest reports.
    static let notice = 0.35
    /// Waiting longer than this for the leader is a seek in the wrong place.
    static let longestHold = 8.0
    /// More film than this does not arrive while anyone cares to wait.
    static let farBehind = 20.0
    /// What is missing often arrives this soon. A viewer who waits longer for
    /// it should at least see the film move.
    static let longestStandstill = 1.0
    /// A seek throws away what is loaded, and only pays once the film arrives
    /// no faster than it plays.
    static let patience = 12.0
    /// What a screen may play before it stops. A player does not go back
    /// without a seek, so one that is ahead holds a frame it has yet to show.
    static let hop = 0.05
    /// Beyond this a phone stops and starts like a TV. Below, it plays a
    /// little faster or slower, which nobody hears.
    static let rateBand = 0.4
    static let rateStart = 0.02

    /// The longest a seek is given. If it lands sooner, the leader must not be
    /// further away than a screen waits.
    static let longestSeek = longestHold - 0.5
    /// What a seek takes to where the film lies ready, and to anywhere else.
    private(set) var seekTime = 0.7, loadTime = 0.7
    private var parked: (at: Double, isCached: Bool)?
    /// Since when it has too little loaded to catch up with the leader.
    private var shortSince: Double?
    /// How often that ended in a seek.
    private var skips = 0
    /// Seeks to what lay ready since it was last on the line.
    private var jumps = 0
    private var startsAt = -Double.infinity
    private var nextFix = -Double.infinity
    private var misses = 0
    private var isFresh = false

    /// The screen is on the line, or getting there on its own.
    private(set) var isSettled = false

    /// The start it asked for has happened.
    func hasStarted(at now: Double) -> Bool { startsAt > -.infinity && now >= startsAt + 0.05 }

    /// How far ahead to park when the whole group seeks. The leader takes its
    /// time to land as well, and has to be seen playing first.
    static func groupMargin(isFixed: Bool) -> Double { isFixed ? 1.5 : 0.9 }

    /// Where to park for a leader that plays on from `leader`.
    func cue(leader: Double, screen: Screen) -> (position: Double, isCached: Bool) {
        let near = leader + seekTime + screen.lead + 0.15
        if screen.hasCached(near) { return (near, true) }
        return (leader + loadTime + screen.lead + 0.15, false)
    }

    /// It just loaded, and shows the frame it is to start.
    /// - Parameter loadTime: How long this film takes to load after a seek.
    mutating func cued(loadTime: Double = 0) {
        self.loadTime = min(Self.longestSeek, max(self.loadTime, loadTime))
        parked(at: 0)
        // That was no seek to learn from.
        parked = nil
    }

    /// Another screen leads now, further on or further back.
    mutating func changedLeader() {
        shortSince = nil
        skips = 0
        jumps = 0
    }

    /// A seek for the whole group, which this screen parks for.
    mutating func parked(at now: Double, isCached: Bool = false) {
        parked = (now, isCached)
        shortSince = nil
        skips = 0
        jumps = 0
        startsAt = -.infinity
        nextFix = -.infinity
        misses = 0
        isSettled = false
    }

    /// Someone else started this screen.
    mutating func started(at when: Double) {
        parked = nil
        shortSince = nil
        startsAt = when
        nextFix = when + 1
        isFresh = true
        misses = 0
        isSettled = false
    }

    /// - Parameters:
    ///   - now: The server's clock.
    mutating func step(line leaderLine: SiloRemoteLine, screen: Screen, duration: Double, correctsByRate: Bool,
                       at now: Double) -> Step {
        guard let line = leaderLine.offset else { return .wait }
        guard now >= startsAt + 0.35 else { return .wait }
        guard screen.isReady else { return .wait }
        let leader = now + line
        // Near the end nothing is left to be in step for.
        guard duration <= 0 || leader < duration - 2 else {
            return screen.isRolling ? ease(screen, to: 1) : starts(at: screen.position, when: now + screen.lead, corrects: false)
        }
        if let parked {
            func learned(_ known: Double) -> Double {
                min(Self.longestSeek, max(0.1, (known + (now - parked.at)) / 2, now - parked.at))
            }
            if parked.isCached { seekTime = learned(seekTime) } else { loadTime = learned(loadTime) }
            self.parked = nil
        }
        if !screen.isRolling { return leaderLine.isSteady ? start(from: screen, line: line, duration: duration, at: now) : .wait }

        let drift = leader - screen.position
        if abs(drift) <= Self.rateBand {
            shortSince = nil
            // A line that keeps up again deserves the usual patience.
            if now > startsAt + Self.patience { skips = 0 }
        }
        if now > startsAt + 5 { isFresh = false }
        let tolerated = isFresh && !screen.isFixed ? Self.freshTolerance : Self.tolerance[min(misses, Self.tolerance.count - 1)]
        if correctsByRate, abs(drift) <= Self.rateBand {
            // A leader whose own start is still to come is not there yet.
            return leaderLine.isSteady || screen.rate != 1 ? nudge(screen, drift) : .wait
        }
        if abs(drift) <= tolerated {
            isSettled = !isFresh || now >= nextFix
            // One that always lands late would otherwise stop again and again.
            if now > nextFix, abs(drift) <= Self.tolerance[0] { misses = 0 }
            return ease(screen, to: 1)
        }
        guard now >= nextFix, leaderLine.isSteady else { return .wait }
        isSettled = false
        return start(from: screen, line: line, duration: duration, at: now)
    }

    private mutating func start(from screen: Screen, line: Double, duration: Double, at now: Double) -> Step {
        let earliest = now + (screen.isRolling && screen.lead <= 0.2 ? Self.rollingLead : screen.lead)
        if screen.isFixed, screen.isRolling {
            misses += 1
            return park(for: now + line, screen: screen, duration: duration, at: now)
        }
        // The parked frame, or the next one, once the leader reaches it.
        let frame = screen.position + (screen.isRolling ? Self.hop : 0), meets = frame - line
        if meets - now > Self.longestHold { return park(for: now + line, screen: screen, duration: duration, at: now) }
        if !screen.isRolling, meets - now > Self.notice + screen.lead { return .wait }
        if meets >= earliest {
            jumps = 0
            return starts(at: frame, when: meets, corrects: screen.isRolling)
        }
        let position = earliest + line
        guard screen.onHand.contains(position) else {
            let leader = now + line
            // A seek to what lies ready throws nothing away. The first one shows
            // how long that takes. If the second is late as well, more of them
            // would only keep the film from playing.
            let jumpsAhead = hasPlayed(screen) && jumps < 2 && cue(leader: leader, screen: screen).isCached
            guard !screen.isFixed, position > screen.onHand.upperBound, !jumpsAhead else {
                if jumpsAhead { jumps += 1 }
                return park(for: leader, screen: screen, duration: duration, at: now)
            }
            let missing = position - max(screen.onHand.upperBound, screen.cachedTo)
            return catchUp(screen, missing: missing, leader: leader, duration: duration, at: now)
        }
        shortSince = nil
        jumps = 0
        return starts(at: position, when: earliest, corrects: screen.isRolling)
    }

    /// Until it has, its viewer waits for that and not for the others. A
    /// screen that led before was never told to start.
    private func hasPlayed(_ screen: Screen) -> Bool { screen.isRolling || startsAt > -.infinity }

    /// Media loads faster than it plays, so what is missing arrives in time.
    /// That takes no longer while the screen plays what it has.
    private mutating func catchUp(_ screen: Screen, missing: Double, leader: Double, duration: Double, at now: Double) -> Step {
        let since = shortSince ?? now
        shortSince = since
        let isTooFar = missing > Self.farBehind && skips == 0
        // On a slow line every seek would end up late again.
        if hasPlayed(screen), isTooFar || now - since > Self.patience * pow(2, Double(skips)) {
            skips += 1
            return park(for: leader, screen: screen, duration: duration, at: now)
        }
        guard !screen.isRolling, now - since > Self.longestStandstill, screen.onHand.upperBound > screen.position else { return .wait }
        return starts(at: screen.position, when: now + screen.lead, corrects: false)
    }

    private mutating func starts(at position: Double, when: Double, corrects: Bool) -> Step {
        startsAt = when
        // After a correction the waits grow: a screen a little apart beats one
        // that keeps stopping.
        nextFix = when + (corrects || misses > 0 ? min(60, 4 * pow(2, Double(misses))) : 1)
        if corrects, !isFresh { misses += 1 }
        isFresh = !corrects
        return .start(position: position, when: when)
    }

    private mutating func park(for leader: Double, screen: Screen, duration: Double, at now: Double) -> Step {
        let target = cue(leader: leader, screen: screen)
        parked = (now, target.isCached)
        shortSince = nil
        // Parking past the end would finish the title here first.
        return .park(duration > 0 ? min(target.position, max(leader, duration - 1)) : target.position)
    }

    /// One steady rate until the drift is gone. Changing the rate costs a few
    /// milliseconds each time, always backwards.
    private mutating func nudge(_ screen: Screen, _ drift: Double) -> Step {
        if screen.rate == 1 {
            isSettled = abs(drift) <= Self.rateStart
            if isSettled { misses = 0 }
            guard !isSettled else { return .wait }
            let change = min(0.04, max(0.005, abs(drift) / 6))
            return ease(screen, to: 1 + (drift > 0 ? change : -change))
        }
        let isDone = screen.rate > 1 ? drift <= -0.005 : drift >= -0.012
        return isDone ? ease(screen, to: 1) : .wait
    }

    private func ease(_ screen: Screen, to rate: Double) -> Step { screen.rate == rate ? .wait : .rate(rate) }
}

/// A screen that stands on a frame until its leader gets there.
///
/// Whoever parks it has to ask for that again and again. Only its leader's
/// arrival starts it, so one that lost its leader, its group or the server, or
/// that others now follow, would stand there for good.
struct SiloRemoteHold: Equatable {
    static let lease = 1.0
    /// A leader that takes longer is followed from wherever it lands.
    static let longest = 12.0
    /// Its own seek may never land.
    static let longestAtAll = 25.0

    private let began: Double
    private var since: Double
    private let longest: Double
    private var renewed: Double

    init(at now: Double, longest: Double = Self.longest) {
        began = now
        since = now
        renewed = now
        self.longest = longest
    }

    /// - Parameter isLoading: This screen could not start yet anyway.
    mutating func renew(at now: Double, isLoading: Bool = false) {
        renewed = now
        if isLoading { since = now }
    }

    /// Playback has to go on.
    func isOver(at now: Double) -> Bool {
        now - renewed > Self.lease || now - since > longest || now - began > Self.longestAtAll
    }
}
