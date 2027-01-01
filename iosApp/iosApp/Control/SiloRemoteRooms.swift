import Foundation

/// The rooms a viewer wants playing, against the ones that are.
///
/// A tap only changes what is wanted, so it shows at once and nothing waits
/// for it. ``next(at:)`` turns the difference into requests, as many at a time
/// as the server takes: one change per room, and a move only on its own. What
/// it holds back or the server refuses goes out again once a room is free.
struct SiloRemoteRooms: Equatable {
    enum Action: String { case add, remove, move }

    /// Why a room's check went out again.
    enum Problem: Equatable {
        case didNotStart, declined, unsupported, noStreams, noChannel, failed

        /// - Parameter reason: What the server says of a room that did not start.
        init(reason: String?) {
            self = reason?.contains("limit") == true ? .noStreams
                : reason == "version_unsupported" ? .unsupported
                : reason == "channel_unavailable" ? .noChannel
                : reason == "declined" ? .declined : .didNotStart
        }
    }

    struct Change: Equatable {
        let action: Action
        let rooms: Set<String>
        /// The server knows of it. What takes it back must not get there first.
        var isTaken = false
    }

    /// How long a room the server keeps refusing is asked for.
    static let patience: TimeInterval = 20

    private struct Wish: Equatable {
        let on: Bool
        let since: Date
    }

    private(set) var playing: Set<String> = []
    private var reachable: Set<String> = []
    /// Sent and not settled, by operation.
    private(set) var changes: [String: Change] = [:]
    private(set) var problems: [String: Problem] = [:]
    private var wishes: [String: Wish] = [:]
    /// What was wanted before every TV was, for turning that off again.
    private var beforeAll: Set<String>?
    /// The account has no stream left for a room that takes over from others,
    /// so one of them has to give up its own first.
    private var needsStream = false
    /// Rooms still starting that the server will not take back. They stop once
    /// they play, if that is still wanted.
    private var starting: Set<String> = []

    // MARK: What to show

    var wanted: Set<String> {
        var rooms = playing
        for (room, wish) in wishes {
            if wish.on { rooms.insert(room) } else { rooms.remove(room) }
        }
        return rooms
    }

    /// Wanted, and not playing yet.
    var joining: Set<String> { wanted.subtracting(playing) }

    var isMoving: Bool { changes.values.contains { $0.action == .move } }

    var isSettled: Bool { wishes.isEmpty && changes.isEmpty }

    // MARK: What the viewer does

    /// Turns one room on or off. The last room stays on: turning it off would
    /// end playback, and that has a button of its own.
    /// - Returns: false when nothing changed.
    @discardableResult
    mutating func toggle(_ room: String, at now: Date) -> Bool {
        let on = !wanted.contains(room)
        if !on, wanted.count == 1 {
            // The room to switch to was tapped first and found no stream. Now
            // that this one may stop, there is one.
            let waiting = problems.filter { $0.value == .noStreams }.keys
            guard waiting.count == 1, let next = waiting.first else { return false }
            wish(next, on: true, at: now)
            wish(room, on: false, at: now)
            needsStream = true
            return true
        }
        beforeAll = nil
        wish(room, on: on, at: now)
        return true
    }

    /// Plays in exactly these rooms.
    @discardableResult
    mutating func set(_ rooms: Set<String>, at now: Date) -> Bool {
        guard !rooms.isEmpty, rooms != wanted else { return false }
        beforeAll = nil
        for room in wanted.symmetricDifference(rooms) { wish(room, on: rooms.contains(room), at: now) }
        return true
    }

    /// Turns every TV on, or goes back to the rooms from before.
    mutating func setAll(_ tvs: Set<String>, leader: String?, at now: Date) {
        if tvs.isSubset(of: wanted) {
            let others = wanted.subtracting(tvs)
            let back = beforeAll?.intersection(wanted) ?? others
            set(back.isEmpty ? Set([leader ?? tvs.min()].compactMap(\.self)) : back, at: now)
        } else {
            let before = wanted
            set(before.union(tvs), at: now)
            beforeAll = before
        }
    }

    mutating func clearProblems() { problems.removeAll() }

    /// Playback ends everywhere, or the viewer turned to another playback.
    mutating func reset() { self = SiloRemoteRooms() }

    /// The device slept. What is wanted counts from now, and what may not have
    /// reached the server is asked for again.
    mutating func resume(at now: Date) {
        wishes = wishes.mapValues { Wish(on: $0.on, since: now) }
        changes = changes.filter(\.value.isTaken)
    }

    private mutating func wish(_ room: String, on: Bool, at now: Date) {
        problems[room] = nil
        starting.remove(room)
        wishes[room] = Wish(on: on, since: now)
        settle()
    }

    // MARK: What the server says

    /// The rooms playing together now, and every room that is reachable.
    mutating func update(playing: Set<String>, reachable: Set<String>) {
        // A room that would not turn off plays on, and says why.
        for room in playing.subtracting(self.playing) { problems[room] = nil }
        self.playing = playing
        self.reachable = reachable
        wishes = wishes.filter { reachable.contains($0.key) }
        playOnIfNothingIsLeft()
        if playing.isEmpty, changes.isEmpty { wishes.removeAll() }
        settle()
    }

    /// The server knows of `operation`.
    mutating func taken(_ operation: String) { changes[operation]?.isTaken = true }

    /// `operation` has finished. Rooms it was to start that do not play did
    /// not make it. `cancelled` rooms were taken back, here or elsewhere.
    mutating func finished(_ operation: String, problem: Problem, cancelled: (String) -> Bool = { _ in false }) {
        guard let change = changes.removeValue(forKey: operation) else { return }
        if change.action == .remove {
            // A room that would not stop is still on.
            for room in change.rooms where playing.contains(room) && wishes[room]?.on == false {
                fail(room, cancelled(room) ? nil : problem)
            }
        } else {
            // Rooms that are off already only play on until this one does.
            // Without a stream to spare they give way first.
            let takesOver = problem == .noStreams && change.action == .add && playing.isDisjoint(with: wanted) && !needsStream
            for room in change.rooms where !playing.contains(room) && wishes[room]?.on == true && !isBusy(room) {
                if takesOver, !cancelled(room) { needsStream = true } else { fail(room, cancelled(room) ? nil : problem) }
            }
        }
        settle()
    }

    /// The server did not take `operation`. A conflict means that a room is
    /// busy with another change, so it is asked for again.
    mutating func refused(_ operation: String, conflict: Bool, at now: Date) {
        guard let change = changes.removeValue(forKey: operation) else { return }
        for room in change.rooms {
            guard let wish = wishes[room], !conflict || now.timeIntervalSince(wish.since) > Self.patience else { continue }
            if change.action == .remove, !playing.contains(room) { starting.insert(room) } else { fail(room, .failed) }
        }
        settle()
    }

    private mutating func fail(_ room: String, _ problem: Problem?) {
        wishes[room] = nil
        problems[room] = problem
        playOnIfNothingIsLeft()
    }

    /// Rooms that were to be replaced play on when nothing replaces them.
    private mutating func playOnIfNothingIsLeft() {
        if wanted.isEmpty { wishes = wishes.filter { $0.value.on || isBusy($0.key) } }
    }

    private func isBusy(_ room: String) -> Bool { changes.values.contains { $0.rooms.contains(room) } }

    /// Forgets wishes that came true. One against a change still under way
    /// stays: that change is about to undo it.
    private mutating func settle() {
        wishes = wishes.filter { playing.contains($0.key) != $0.value.on || isBusy($0.key) }
        if !playing.isDisjoint(with: wanted) || wanted.isEmpty { needsStream = false }
        starting = starting.filter { isBusy($0) }
    }

    // MARK: What to send

    /// The changes to send now. Each is under way until it finishes or is
    /// refused.
    mutating func next(operation: () -> String = { UUID().uuidString.lowercased() }) -> [(id: String, change: Change)] {
        guard !playing.isEmpty, !isMoving else { return [] }
        let wanted = wanted
        if needsStream {
            guard changes.isEmpty, let next = wanted.min() else { return [] }
            // A move hands the stream over, from one room to one other.
            guard playing.count > 1 else { return [send(.move, [next], operation())] }
            return playing.sorted().dropFirst().map { send(.remove, [$0], operation()) }
        }
        // One room gives way to one other: a single stream, handed over.
        if changes.isEmpty, playing.count == 1, wanted.count == 1, wanted != playing {
            return [send(.move, wanted, operation())]
        }
        var requests: [(id: String, change: Change)] = []
        let leaving = changes.values.filter { $0.action == .remove }.reduce(into: Set<String>()) { $0.formUnion($1.rooms) }
        // Unwanted before it even started. Its start is still to come.
        let takenBack = joinsUnderWay.subtracting(wanted).subtracting(leaving).subtracting(starting).intersection(reachable)
        // A room to hand over to comes first. The others stop once it plays.
        let removed = playing.intersection(wanted).subtracting(leaving).isEmpty
            ? [] : playing.subtracting(wanted).filter { !isBusy($0) }
        let added = wanted.subtracting(playing).filter { !isBusy($0) }
        let movesNext = playing.count == 1 && wanted.count == 1 && wanted != playing && !added.isEmpty
        // One at a time: a room that is busy or declines must not hold up the
        // others.
        for room in takenBack.union(removed).sorted() { requests.append(send(.remove, [room], operation())) }
        if !movesNext { for room in added.sorted() { requests.append(send(.add, [room], operation())) } }
        return requests
    }

    /// Rooms that an unfinished add or move still has to start.
    private var joinsUnderWay: Set<String> {
        changes.values.filter { $0.action != .remove && $0.isTaken }.reduce(into: Set<String>()) { $0.formUnion($1.rooms) }
            .subtracting(playing)
    }

    private mutating func send(_ action: Action, _ rooms: Set<String>, _ id: String) -> (id: String, change: Change) {
        let change = Change(action: action, rooms: rooms)
        changes[id] = change
        return (id, change)
    }
}
