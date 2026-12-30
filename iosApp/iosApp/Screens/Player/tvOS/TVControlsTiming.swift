#if os(tvOS)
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

    private var pacing: Task<Void, Never>?

    /// Every other movie loads ahead a minute at a time for its first five
    /// minutes instead of as fast as it can, to compare the two in the log.
    func playbackStarted(_ player: PlayerViewModel) {
        pacing?.cancel()
        let plays = UserDefaults.standard.integer(forKey: "trialPlays") + 1
        UserDefaults.standard.set(plays, forKey: "trialPlays")
        let isPaced = !plays.isMultiple(of: 2)
        logger.notice("[ControlsTiming] playback \(plays, privacy: .public) loads ahead \(isPaced ? "a minute at a time" : "at full speed", privacy: .public)")
        player.limitReadAhead(to: isPaced ? 60 : nil)
        guard isPaced else { return }
        pacing = Task { [weak player] in
            for minutes in 2...10 {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                player?.limitReadAhead(to: Double(minutes) * 60)
            }
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled { player?.limitReadAhead(to: nil) }
        }
    }

    func pressed(_ what: String) {
        start = (what, CACurrentMediaTime())
        used = Self.processorTime()
        note("pressed")
    }

    func note(_ event: String) {
        guard let start else { return }
        let elapsed = Int((CACurrentMediaTime() - start.at) * 1000)
        // Main thread time near the elapsed time: our own work. Far below it:
        // the main thread waited, for a core or for something else.
        let now = Self.processorTime()
        let main = Int((now.main - used.main) * 1000), app = Int((now.app - used.app) * 1000)
        logger.notice("[ControlsTiming] \(start.what, privacy: .public): \(event, privacy: .public) +\(elapsed, privacy: .public) ms, main thread ran \(main, privacy: .public) ms, whole app \(app, privacy: .public) ms")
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
        if [1, 2, 3, 10, 30].contains(frames) { note("frame \(frames), \(Int(link.duration * 1000)) ms each") }
        guard frames >= 30 else { return }
        link.invalidate()
        self.link = nil
        start = nil
    }
}
#endif
