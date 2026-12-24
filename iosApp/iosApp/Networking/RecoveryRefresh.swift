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
    @ObservationIgnored private(set) var isResting = false
    /// The session with a recovery during the rest.
    @ObservationIgnored private var owedTo: UInt64?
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

    private func beginRest() {
        isResting = true
        Task {
            await rest()
            isResting = false
            if owedTo != nil { due += 1 }
        }
    }
}
