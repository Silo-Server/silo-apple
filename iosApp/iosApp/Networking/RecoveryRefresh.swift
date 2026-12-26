import Foundation
import Observation

/// Spaces out what the app loads again each time the server comes back. That
/// load goes to the same server: if a part of it made the server look gone
/// again, the two would otherwise start each other without end.
@MainActor
@Observable
final class RecoveryRefresh {
    /// Changes when a refresh that had to wait may run. Whoever sees it
    /// decides with ``claim(for:if:)`` whether it still should.
    private(set) var due = 0
    /// Counts the refreshes. Pages on screen load again on the same beat, and
    /// so rest as long in between.
    private(set) var count = 0
    @ObservationIgnored private(set) var isResting = false
    /// The session with a recovery during the rest.
    @ObservationIgnored private var owedTo: UInt64?
    /// When the last refresh began.
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    /// Whether a page has retried since.
    @ObservationIgnored private var hasPageRetried = false
    @ObservationIgnored private let rest: () async -> Void

    init(rest: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(30)) }) {
        self.rest = rest
    }

    /// Whether to refresh now. Otherwise it is ``due`` after the rest that
    /// follows the last one.
    func serverIsBack(for session: UInt64) -> Bool {
        guard !isResting else {
            owedTo = session
            return false
        }
        beginRest()
        return true
    }

    /// Whether to run the refresh that is ``due``. One that no longer makes
    /// sense is dropped and starts no rest, so the next recovery need not wait.
    func claim(for session: UInt64, if isWanted: Bool) -> Bool {
        let isOwed = owedTo == session && !isResting
        owedTo = nil
        guard isOwed, isWanted else { return false }
        beginRest()
        return true
    }

    /// Whether an error that appears now can still come from the outage. A
    /// request sent into it takes up to 15 seconds to fail, and the health
    /// check that follows up to 5. Once a page has retried, the next error on
    /// a page that is shown may be what that retry got, so it waits for the
    /// next recovery. Hidden pages don't retry, so their errors still count.
    func explainsNewError(onShownPage isShown: Bool, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let lastRefresh, now - lastRefresh < .seconds(20) else { return false }
        return !isShown || !hasPageRetried
    }

    func notePageRetried() { hasPageRetried = true }

    private func beginRest() {
        isResting = true
        lastRefresh = .now
        hasPageRetried = false
        count += 1
        Task {
            await rest()
            isResting = false
            if owedTo != nil { due += 1 }
        }
    }
}
