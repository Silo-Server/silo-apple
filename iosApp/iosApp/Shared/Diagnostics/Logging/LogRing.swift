#if os(iOS) || os(tvOS)
import Foundation
import os

struct LogRingSnapshot: Equatable {
    let lines: [String]
    let droppedCount: Int
}

final class LogRing {
    static let defaultCapacity = 4000

    private let capacity: Int
    private var lines: [String?]
    private var generation: UInt64 = 0
    private var nextIndex = 0
    private var count = 0
    private var droppedCount = 0
    private let lock = OSAllocatedUnfairLock()

    init(capacity: Int = LogRing.defaultCapacity) {
        precondition(capacity > 0, "LogRing capacity must be positive")
        self.capacity = capacity
        self.lines = Array(repeating: nil, count: capacity)
    }

    var currentGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }

    func append(_ line: String, generation expected: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard expected == nil || generation == expected else { return }
        lines[nextIndex] = line
        nextIndex = (nextIndex + 1) % capacity
        if count == capacity {
            droppedCount += 1
        } else {
            count += 1
        }
    }

    func snapshot() -> LogRingSnapshot {
        lock.lock()
        let start = count == capacity ? nextIndex : 0
        let snapshotLines = (0..<count).compactMap { offset in
            lines[(start + offset) % capacity]
        }
        let dropped = droppedCount
        lock.unlock()
        return LogRingSnapshot(lines: snapshotLines, droppedCount: dropped)
    }

    /// Drops every buffered line and resets the dropped-line counter. Used when
    /// the active diagnostics binding changes so a new binding's manual report
    /// or crash snapshot cannot include the previous binding's log lines.
    func clear() {
        lock.lock()
        generation &+= 1
        for index in lines.indices {
            lines[index] = nil
        }
        nextIndex = 0
        count = 0
        droppedCount = 0
        lock.unlock()
    }
}
#endif
