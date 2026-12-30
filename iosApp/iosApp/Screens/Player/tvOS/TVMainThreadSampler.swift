#if os(tvOS)
import Darwin
import Foundation
import OSLog

// TRIAL ONLY. While the controls are on their way, looks every 10 ms at what
// the main thread is doing, and logs the most frequent answers when they took
// long. Not for a pull request.
final class TVMainThreadSampler: @unchecked Sendable {
    static let depth = 28, most = 400
    private let main: thread_t
    private let stack: ClosedRange<UInt>
    /// Allocated before: nothing may allocate while the main thread stands still.
    private let addresses = UnsafeMutablePointer<UInt>.allocate(capacity: depth * most)
    private var count = 0
    private var isRunning = false
    private let lock = NSLock()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "silo", category: "ControlsTiming")

    @MainActor init() {
        main = pthread_mach_thread_np(pthread_self())
        let top = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stack = (top - UInt(pthread_get_stacksize_np(pthread_self())))...(top - 16)
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !isRunning else { count = 0; return }
        isRunning = true
        count = 0
        let thread = Thread { [self] in
            while true {
                usleep(10_000)
                lock.lock()
                guard isRunning, count < Self.most else { isRunning = false; lock.unlock(); return }
                look()
                lock.unlock()
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func look() {
        #if arch(arm64)
        let row = addresses + count * Self.depth
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<UInt32>.size)
        guard thread_suspend(main) == KERN_SUCCESS else { return }
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) { thread_get_state(main, ARM_THREAD_STATE64, $0, &size) }
        }
        var found = 0
        if result == KERN_SUCCESS {
            // x0...x28, fp, lr, sp, pc
            withUnsafePointer(to: &state) {
                let words = UnsafeRawPointer($0).assumingMemoryBound(to: UInt.self)
                row[0] = words[32] & 0x7FFF_FFFF_FFFF
                row[1] = words[30] & 0x7FFF_FFFF_FFFF
                found = 2
                var frame = words[29]
                while found < Self.depth, stack.contains(frame), frame % 8 == 0 {
                    let pair = UnsafePointer<UInt>(bitPattern: frame)!
                    row[found] = pair[1] & 0x7FFF_FFFF_FFFF
                    found += 1
                    guard pair[0] > frame else { break }
                    frame = pair[0]
                }
            }
        }
        thread_resume(main)
        for index in found..<Self.depth { row[index] = 0 }
        if found > 0 { count += 1 }
        #endif
    }

    func stop(report: Bool) {
        lock.lock()
        isRunning = false
        let rows = (0..<count).map { row in (0..<Self.depth).map { addresses[row * Self.depth + $0] }.filter { $0 != 0 } }
        lock.unlock()
        guard report, !rows.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [logger] in
            var totals: [[UInt]: Int] = [:]
            for row in rows { totals[Array(row.prefix(18)), default: 0] += 1 }
            for (rank, entry) in totals.sorted(by: { $0.value > $1.value }).prefix(6).enumerated() {
                logger.notice("[ControlsTiming] main \(rank, privacy: .public): \(entry.value, privacy: .public) of \(rows.count, privacy: .public) looks")
                for (index, address) in entry.key.enumerated() {
                    logger.notice("[ControlsTiming] main \(rank, privacy: .public).\(index, privacy: .public) \(Self.name(address), privacy: .public)")
                }
            }
        }
    }

    private static func name(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let base = info.dli_fbase else { return String(address, radix: 16) }
        let image = info.dli_fname.map { String(cString: $0).split(separator: "/").last.map(String.init) ?? "" } ?? ""
        let symbol = info.dli_sname.map { String(String(cString: $0).prefix(110)) } ?? "?"
        return "\(image)+0x\(String(address - UInt(bitPattern: base), radix: 16)) \(symbol)"
    }
}
#endif
