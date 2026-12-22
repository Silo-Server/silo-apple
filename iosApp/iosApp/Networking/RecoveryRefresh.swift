import Foundation

/// Spaces out what the app loads again each time the server comes back. That
/// load goes to the same server: if a part of it made the server look gone
/// again, the two would otherwise start each other without end.
@MainActor
final class RecoveryRefresh {
    private let rest: () async -> Void
    private(set) var isResting = false
    /// For a recovery during the rest, so that each one is followed by a refresh.
    private var owed: (@MainActor () -> Void)?

    init(rest: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(30)) }) {
        self.rest = rest
    }

    /// Runs `refresh` now, or after the rest that follows the last one.
    func serverIsBack(_ refresh: @escaping @MainActor () -> Void) {
        guard !isResting else {
            owed = refresh
            return
        }
        isResting = true
        refresh()
        Task {
            await rest()
            isResting = false
            guard let owed else { return }
            self.owed = nil
            serverIsBack(owed)
        }
    }
}
