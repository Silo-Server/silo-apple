#if os(tvOS)
import AetherEngine
import OSLog
import QuartzCore

// TRIAL ONLY. Logs how long the controls take to reach the screen after a
// press, to find out why they are late over Dolby Vision. Not for a pull request.
@MainActor
final class TVControlsTiming: NSObject {
    static let shared = TVControlsTiming()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "silo", category: "ControlsTiming")
    private var start: (what: String, at: CFTimeInterval)?
    private var link: CADisplayLink?
    private var frames = 0
    private var used = (app: 0.0, main: 0.0)

    private lazy var sampler = TVMainThreadSampler()
    private var asked = (count: 0, seconds: 0.0, longest: 0.0)

    /// Times a question to the system's player, which the main thread waits for.
    func timed<Answer>(_ question: () -> Answer) -> Answer {
        guard start != nil else { return question() }
        let began = CACurrentMediaTime()
        defer {
            let took = CACurrentMediaTime() - began
            asked = (asked.count + 1, asked.seconds + took, max(asked.longest, took))
        }
        return question()
    }

    /// Every other playback writes the video past the system's file cache, to
    /// compare the two in the log.
    func playbackLoads() {
        let plays = UserDefaults.standard.integer(forKey: "trialPlays") + 1
        UserDefaults.standard.set(plays, forKey: "trialPlays")
        SegmentFileCaching.bypassesFileCache = plays.isMultiple(of: 2)
        logger.notice("[ControlsTiming] playback \(plays, privacy: .public) \(plays.isMultiple(of: 2) ? "NEW: keeps video out of memory" : "OLD: as before", privacy: .public)")
    }

    /// Pages the app had to read back from storage so far.
    private static func pageReads() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_majflt
    }
    private var pages = 0

    func pressed(_ what: String) {
        start = (what, CACurrentMediaTime())
        used = Self.processorTime()
        asked = (0, 0, 0)
        pages = Self.pageReads()
        sampler.start()
        note("pressed")
    }

    func note(_ event: String) {
        guard let start else { return }
        let elapsed = Int((CACurrentMediaTime() - start.at) * 1000)
        // Main thread time near the elapsed time: our own work. Far below it:
        // the main thread waited, for a core or for something else.
        let now = Self.processorTime()
        let main = Int((now.main - used.main) * 1000), app = Int((now.app - used.app) * 1000)
        logger.notice("[ControlsTiming] \(start.what, privacy: .public): \(event, privacy: .public) +\(elapsed, privacy: .public) ms, main thread ran \(main, privacy: .public) ms, whole app \(app, privacy: .public) ms, read \(Self.pageReads() - self.pages, privacy: .public) pages back, asked the player \(self.asked.count, privacy: .public) times for \(Int(self.asked.seconds * 1000), privacy: .public) ms, longest \(Int(self.asked.longest * 1000), privacy: .public) ms")
    }

    /// Seconds of processor time so far.
    private static func processorTime() -> (app: Double, main: Double) {
        func seconds(_ clock: clockid_t) -> Double { Double(clock_gettime_nsec_np(clock)) / 1e9 }
        return (seconds(CLOCK_PROCESS_CPUTIME_ID), seconds(CLOCK_THREAD_CPUTIME_ID))
    }

    func appeared() {
        guard start != nil else { return }
        note("controls in the view")
        frames = 0
        link?.invalidate()
        link = CADisplayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        frames += 1
        if frames == 1, let start { sampler.stop(report: CACurrentMediaTime() - start.at > (UserDefaults.standard.object(forKey: "trialReportAfter") as? Double ?? 0.3)) }
        if [1, 2, 3, 10, 30].contains(frames) { note("frame \(frames), \(Int(link.duration * 1000)) ms each") }
        guard frames >= 30 else { return }
        link.invalidate()
        self.link = nil
        start = nil
    }
}
#endif
