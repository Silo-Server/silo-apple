#if os(tvOS)
import OSLog
import SwiftUI

// TRIAL ONLY. Shows in a corner what each press was taken for and how long it
// lasted, so the timings can be settled on a real remote. Not for a pull request.
@MainActor
@Observable
final class TVInputTrial {
    static let shared = TVInputTrial()
    private(set) var lines: [String] = []
    @ObservationIgnored private var wait: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "silo", category: "InputTrial")

    func note(_ line: String) {
        logger.notice("[InputTrial] \(line, privacy: .public)")
        lines = Array(([line] + lines).prefix(5))
    }

    func press(_ direction: TVPressCaptureView.ArrowDirection, lasted: TimeInterval) {
        note("\(direction) released after \(Self.seconds(lasted))")
    }

    /// Times how long after a skip the position runs on again.
    func timePicture(_ what: String, position: @escaping @MainActor () -> Double?) {
        wait?.cancel()
        let start = ProcessInfo.processInfo.systemUptime
        wait = Task {
            var last: Double?
            var steps = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                guard elapsed < 20 else { return note("\(what): no picture after 20 s") }
                guard let now = position() else { continue }
                if let last, now > last, now - last < 1 { steps += 1 } else if let last, now != last { steps = 0 }
                last = now
                if steps == 2 { return note("\(what): picture back after \(Self.seconds(elapsed))") }
            }
        }
    }

    static func seconds(_ value: TimeInterval) -> String { String(format: "%.2f s", value) }
}

struct TVInputTrialReadout: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(TVInputTrial.shared.lines.enumerated()), id: \.offset) { index, line in
                Text(verbatim: line).opacity(index == 0 ? 1 : 0.6)
            }
        }
        .font(.system(size: 22, weight: .medium, design: .monospaced))
        .foregroundStyle(.white)
        .padding(14)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .opacity(TVInputTrial.shared.lines.isEmpty ? 0 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 210)
        .padding(.horizontal, 20)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
