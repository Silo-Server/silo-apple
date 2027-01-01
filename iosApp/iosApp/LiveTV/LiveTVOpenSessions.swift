import Foundation

/// The server sessions that a player opened for its channels, each until the
/// server has confirmed its end. What was open at one moment tells later
/// whether the channel of that moment is over.
struct LiveTVOpenSessions: Equatable, Sendable {
    /// Starts without an answer.
    private var starts: Set<UUID> = []
    private var sessions: Set<String> = []
    /// What came of the starts.
    private var answers: [UUID: String] = [:]

    /// How long after a stop that failed the next ones are sent. The server
    /// gives up a session that it hears nothing from within a minute.
    static let stopsAgain: [TimeInterval] = [1, 3, 10, 30]
    static let lapse: TimeInterval = 60

    mutating func begin(_ start: UUID) { starts.insert(start) }

    /// - Parameter session: Nil when nothing came of it.
    mutating func answer(_ start: UUID, with session: String?) {
        starts.remove(start)
        guard let session else { return }
        answers[start] = session
        sessions.insert(session)
    }

    mutating func add(_ session: String) { sessions.insert(session) }

    mutating func end(_ session: String) {
        sessions.remove(session)
        answers = answers.filter { $0.value != session }
    }

    var isEmpty: Bool { starts.isEmpty && sessions.isEmpty }

    func contains(_ session: String) -> Bool { sessions.contains(session) }

    /// Whether everything that was open at `moment` has ended since.
    func hasEnded(since moment: Self) -> Bool {
        starts.isDisjoint(with: moment.starts) && sessions.isDisjoint(with: moment.sessions)
            && moment.starts.allSatisfy { answers[$0] == nil }
    }
}
