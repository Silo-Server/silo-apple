import Foundation
@testable import Silo

/// A clock and timers a test moves by hand. `advance` runs the timers that
/// come due, in order. `sleep` moves the clock without running timers, as a
/// device asleep does.
@MainActor
final class LiveTVManualScheduler: LiveTVScheduler {
    private final class Pending: LiveTVTimer {
        let fireAt: TimeInterval
        let order: Int
        let run: @MainActor () -> Void
        var cancelled = false

        init(fireAt: TimeInterval, order: Int, run: @escaping @MainActor () -> Void) {
            self.fireAt = fireAt
            self.order = order
            self.run = run
        }

        func cancel() { cancelled = true }
    }

    static let epoch = Date(timeIntervalSince1970: 1_767_377_045) // 2026-01-02T18:04:05Z

    /// Time timers count, and time they do not (sleep).
    private var timerTime: TimeInterval = 0
    private var asleep: TimeInterval = 0
    private var pending: [Pending] = []
    private var scheduled = 0

    var now: Date { Self.epoch.addingTimeInterval(timerTime + asleep) }

    func schedule(after delay: TimeInterval, _ run: @escaping @MainActor () -> Void) -> LiveTVTimer {
        scheduled += 1
        let timer = Pending(fireAt: timerTime + max(0, delay), order: scheduled, run: run)
        pending.append(timer)
        return timer
    }

    func hasTimer(after interval: TimeInterval) -> Bool {
        pending.contains { !$0.cancelled && $0.fireAt == timerTime + interval }
    }

    func advance(by interval: TimeInterval) {
        let target = timerTime + interval
        while true {
            pending.removeAll(where: \.cancelled)
            guard let next = pending
                .filter({ $0.fireAt <= target })
                .min(by: { ($0.fireAt, $0.order) < ($1.fireAt, $1.order) }) else { break }
            pending.removeAll { $0 === next }
            timerTime = max(timerTime, next.fireAt)
            next.run()
        }
        timerTime = target
    }

    func sleep(for interval: TimeInterval) {
        asleep += interval
    }
}

/// The tune endpoint as a test drives it: answers come from `answers` in
/// order (the last repeats), or are held until the test settles them.
@MainActor
final class LiveTVTuneStub {
    typealias Answer = () -> Result<LiveTVTune, Error>?

    struct Held {
        let channelId: String
        let settle: @MainActor (Result<LiveTVTune, Error>) -> Void
    }

    private var answers: [Answer]
    private(set) var calls: [String] = []
    private(set) var held: [Held] = []

    /// An answer of `nil` holds the tune until the test settles it.
    init(_ answers: [Answer]) {
        self.answers = answers
    }

    var tune: ChannelTuner.Tune {
        // Strong on purpose: a tuner outlives the test's own reference to
        // its stub, and its timers keep asking.
        { channelId, answer in
            let index = min(self.calls.count, self.answers.count - 1)
            self.calls.append(channelId)
            if let result = self.answers[index]() {
                answer(result)
            } else {
                self.held.append(Held(channelId: channelId, settle: answer))
            }
        }
    }

    func settle(_ index: Int = 0, with result: Result<LiveTVTune, Error>) {
        held.remove(at: index).settle(result)
    }
}

enum LiveTVFixtures {
    static func program(_ id: String, channelId: String = "ch", start: Date, end: Date) -> LiveTVProgram {
        LiveTVProgram(id: id, channelId: channelId, startAt: start, endAt: end, title: id)
    }

    @MainActor
    static func onAir(
        _ programId: String, fileId: String, slotEnd: Date, position: Double = 2045,
        scheduler: LiveTVManualScheduler, revision: String = "rev"
    ) -> LiveTVTune {
        LiveTVTune(
            status: "on_air", serverTime: scheduler.now, lineupRevision: revision, fileId: fileId,
            mediaItemId: "item-\(programId)", startPositionSeconds: position, slotEndAt: slotEnd,
            program: program(programId, start: slotEnd.addingTimeInterval(-3600), end: slotEnd)
        )
    }

    @MainActor
    static func unavailable(retryAfter seconds: Int, scheduler: LiveTVManualScheduler) -> LiveTVTune {
        LiveTVTune(
            status: "unavailable", serverTime: scheduler.now, lineupRevision: "rev",
            retryAfterSeconds: seconds
        )
    }

    static func problem(_ identifier: String, status: Int) -> Error {
        APIv2Error.problem(APIv2Problem(
            type: "https://siloserver.org/docs/api/v2/problems/\(identifier)", title: identifier,
            status: status, detail: identifier, instance: nil, errors: nil
        ))
    }

    static let notFound = problem("not_found", status: 404)
    static let unreachable: Error = URLError(.notConnectedToInternet)
}
