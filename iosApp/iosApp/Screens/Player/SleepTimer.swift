import Foundation
import SwiftUI

/// Session-scoped sleep timer: pauses playback after the requested interval
/// (or when the active audiobook chapter finishes) and exposes
/// `remainingSeconds` for countdown displays. Main-actor so its countdown task,
/// and the pause it fires, run on the main thread.
@MainActor
@Observable
final class SleepTimer {
    enum Mode: Equatable {
        case off
        case minutes(Int)
        case endOfChapter
    }

    private(set) var mode: Mode = .off
    private(set) var isActive: Bool = false
    private(set) var remainingSeconds: Int = 0

    var isEndOfChapter: Bool { mode == .endOfChapter }

    var activePresetMinutes: Int? {
        if case .minutes(let minutes) = mode { return minutes }
        return nil
    }

    private var task: Task<Void, Never>?
    private var onFire: (@MainActor () -> Void)?

    /// Install the callback that performs the pause action.
    func configure(onFire: @escaping @MainActor () -> Void) {
        self.onFire = onFire
    }

    /// Start or replace the timer. `minutes <= 0` cancels instead.
    func start(minutes: Int) { start(seconds: minutes * 60) }

    /// Also goes on with what another player's timer had left.
    func start(seconds: Int) {
        cancel()
        guard seconds > 0 else { return }
        mode = .minutes((seconds + 59) / 60)
        isActive = true
        remainingSeconds = seconds

        task = Task { [weak self] in
            while let self, self.isActive, self.remainingSeconds > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if self.remainingSeconds > 0 { self.remainingSeconds -= 1 }
            }
            guard let self, self.isActive, self.mode != .endOfChapter else { return }
            self.onFire?()
            self.mode = .off
            self.isActive = false
            self.remainingSeconds = 0
        }
    }

    /// Pause playback once the current chapter reaches its end. The owning
    /// player refreshes `remainingSeconds` as playback progresses and invokes
    /// `triggerEndOfChapter()` when the boundary is reached.
    func startEndOfChapter(remainingSeconds: Int = 0) {
        cancel()
        mode = .endOfChapter
        isActive = true
        self.remainingSeconds = max(0, remainingSeconds)
    }

    /// Updates the displayed countdown while in `.endOfChapter` mode without
    /// publishing redundant writes when the rounded second has not changed.
    func updateEndOfChapterRemaining(_ seconds: Int) {
        guard mode == .endOfChapter else { return }
        let clamped = max(0, seconds)
        if remainingSeconds != clamped {
            remainingSeconds = clamped
        }
    }

    /// Fires the installed pause callback and clears `.endOfChapter` state.
    func triggerEndOfChapter() {
        guard mode == .endOfChapter, isActive else { return }
        mode = .off
        isActive = false
        remainingSeconds = 0
        onFire?()
    }

    func cancel() {
        task?.cancel()
        task = nil
        mode = .off
        isActive = false
        remainingSeconds = 0
    }
}

extension SleepTimer {
    /// The durations the player offers, in minutes. 0 is Off.
    static let durationOptions = [0, 5, 15, 30, 45, 60, 120]

    static func durationLabel(minutes: Int) -> LocalizedStringResource {
        switch minutes {
        case ...0: .playerSleepTimerOff
        case ..<60: .playerSleepTimerMinutesOption(minutes)
        default: .playerSleepTimerHours(minutes / 60)
        }
    }

    /// The option a picker shows as chosen: Off when idle or in chapter mode,
    /// otherwise the shortest duration that still covers the time left.
    var selectedDurationOption: Int {
        guard isActive, !isEndOfChapter else { return 0 }
        let minutes = (remainingSeconds + 59) / 60
        return Self.durationOptions.first { $0 >= minutes } ?? Self.durationOptions.last ?? 0
    }
}
