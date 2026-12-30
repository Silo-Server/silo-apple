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

    func pressed(_ what: String) {
        start = (what, CACurrentMediaTime())
        note("pressed")
    }

    func note(_ event: String) {
        guard let start else { return }
        let elapsed = Int((CACurrentMediaTime() - start.at) * 1000)
        logger.notice("[ControlsTiming] \(start.what, privacy: .public): \(event, privacy: .public) +\(elapsed, privacy: .public) ms")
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
