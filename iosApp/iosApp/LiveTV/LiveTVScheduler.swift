import Foundation

/// A pending call from a ``LiveTVScheduler``.
@MainActor
protocol LiveTVTimer: AnyObject {
    func cancel()
}

/// The clock and timers the channel logic runs on. A timer does not count
/// the time a device sleeps and runs late in the background, so callers that
/// wait for an instant compare ``now`` again when their timer fires.
@MainActor
protocol LiveTVScheduler: AnyObject {
    /// This device's clock.
    var now: Date { get }
    func schedule(after delay: TimeInterval, _ run: @escaping @MainActor () -> Void) -> LiveTVTimer
}

/// The device's own clock and `Task.sleep`.
@MainActor
final class LiveTVSystemScheduler: LiveTVScheduler {
    static let shared = LiveTVSystemScheduler()

    var now: Date { Date() }

    func schedule(after delay: TimeInterval, _ run: @escaping @MainActor () -> Void) -> LiveTVTimer {
        let timer = TaskTimer()
        timer.task = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(max(0, delay)))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            run()
        }
        return timer
    }

    private final class TaskTimer: LiveTVTimer {
        var task: Task<Void, Never>?
        func cancel() { task?.cancel() }
    }
}

/// The server's clock, as far as TV answers have shown it. The guide and
/// every tune carry `server_time`; the difference to this device's clock when
/// the answer arrived places the now-line and times slot ends, so a device
/// whose clock is minutes off still shows what is on air.
struct LiveTVServerClock: Equatable, Sendable {
    /// Server time minus this device's clock.
    private(set) var offset: TimeInterval = 0

    /// Records the offset from an answer that just arrived.
    mutating func note(serverTime: Date, receivedAt: Date) {
        let next = serverTime.timeIntervalSince(receivedAt)
        guard next.isFinite else { return }
        offset = next
    }

    /// The server's time at `deviceNow`.
    func serverNow(deviceNow: Date) -> Date {
        deviceNow.addingTimeInterval(offset)
    }
}
