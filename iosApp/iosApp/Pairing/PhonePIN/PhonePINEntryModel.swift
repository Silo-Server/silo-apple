#if os(iOS)
import Foundation

/// Entering a profile's PIN on this device for a TV that waits for it.
@MainActor
@Observable
final class PhonePINEntryModel {
    enum Phase: Equatable {
        case loading
        /// The keypad.
        case entry(PINRequestSummary)
        /// The request couldn't be read. Try Again reads it once more.
        case offline
        /// Five wrong PINs.
        case failed
        case ended
        case done
    }

    enum Message: Equatable {
        case wrong
        /// `minutes` is nil when the server didn't say how long.
        case limited(minutes: Int?)
        case noAnswer

        var text: LocalizedStringResource {
            switch self {
            case .wrong: .pinWrong
            case .limited(let minutes?): .phonePinLimitedMinutes(minutes)
            case .limited(nil): .phonePinLimitedLater
            case .noAnswer: .phonePinRequestFailed
            }
        }
    }

    private(set) var phase: Phase = .loading
    private(set) var message: Message?
    private(set) var isChecking = false
    /// Bumped after every PIN that didn't open the profile; clears the entry.
    private(set) var errorCount = 0
    /// The end of the wait after too many tries.
    private(set) var lockedUntil: Date?

    var isLocked: Bool { lockedUntil != nil }

    private let serverURL: String
    private let target: PhonePINTarget
    private let api: any PhonePINChecking
    private let now: () -> Date
    private var wait: Task<Void, Never>?

    init(serverURL: String, target: PhonePINTarget, api: any PhonePINChecking = PhonePINAPI(),
         now: @escaping () -> Date = { Date() }) {
        self.serverURL = serverURL
        self.target = target
        self.api = api
        self.now = now
    }

    func load() async {
        lockedUntil = nil
        message = nil
        phase = .loading
        do {
            let summary = try await api.summary(serverURL: serverURL, target: target)
            guard !Task.isCancelled else { return }
            phase = summary.status == "pending" ? .entry(summary) : .ended
        } catch {
            guard !Task.isCancelled else { return }
            phase = error as? PhonePINAPI.Failure == .ended ? .ended : .offline
        }
    }

    /// Sends one check. It is never repeated by itself: each one counts.
    func submit(_ pin: String) async {
        guard case .entry = phase, !isChecking, !isLocked else { return }
        isChecking = true
        message = nil
        defer { isChecking = false }
        do {
            let check = try await api.verify(serverURL: serverURL, target: target, pin: pin)
            if check.valid {
                phase = .done
            } else if check.status == "pending" {
                reject(.wrong)
            } else {
                phase = .failed
            }
        } catch PhonePINAPI.Failure.ended {
            phase = .ended
        } catch PhonePINAPI.Failure.limited(let retryAfter) {
            lock(for: retryAfter)
        } catch {
            reject(.noAnswer)
        }
    }

    func stop() { wait?.cancel() }

    private func reject(_ message: Message) {
        self.message = message
        errorCount += 1
    }

    private func lock(for retryAfter: TimeInterval?) {
        // The header is server input; a day is far past any real wait.
        guard let retryAfter, retryAfter > 0, retryAfter <= 86_400 else { return reject(.limited(minutes: nil)) }
        let until = now().addingTimeInterval(retryAfter)
        lockedUntil = until
        reject(.limited(minutes: Self.minutes(retryAfter)))
        wait?.cancel()
        wait = Task { [weak self] in
            while let self, !Task.isCancelled {
                let left = until.timeIntervalSince(self.now())
                // The request may have ended during the wait.
                guard left > 0 else { return await self.load() }
                self.message = .limited(minutes: Self.minutes(left))
                try? await Task.sleep(for: .seconds(min(left, 1)))
            }
        }
    }

    private static func minutes(_ seconds: TimeInterval) -> Int { max(1, Int((seconds / 60).rounded(.up))) }
}
#endif
