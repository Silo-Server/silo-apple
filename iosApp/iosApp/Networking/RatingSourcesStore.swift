import Foundation

/// The rating sources the server shows, from `GET /api/v2/capabilities/ratings`.
///
/// Sort lists offer a rating sort (RT Critic, RT Audience) only while its
/// source is shown, as the web client does. Follows `ShuffleFeatureStore`:
/// probed once per session, reset on profile and server switch, and a failed
/// probe keeps the previous answer. Empty until the first answer, so a rating
/// the server may hide is never offered early.
@MainActor
@Observable
final class RatingSourcesStore {
    static let shared = RatingSourcesStore()

    private var confirmed: Set<String>?
    var shown: Set<String> {
        confirmed ?? (api === SiloAPI.shared ? SessionConfiguration.shared.layout.ratings : nil) ?? []
    }

    /// Bumped on every `reset()` so a probe that finishes after a sign-out or
    /// profile switch discards its result.
    private var generation = 0
    private var started: UInt64 = 0
    private var applied: UInt64 = 0

    private let api: SiloAPI

    init(api: SiloAPI = .shared) {
        self.api = api
    }

    func refresh() async {
        let gen = generation
        started &+= 1
        let read = started
        let owner = api.ownerSnapshot
        let probed = try? await api.shownRatingSources()
        guard gen == generation, read > applied, owner == api.ownerSnapshot else { return }
        if let probed, !Task.isCancelled {
            applied = read
            confirmed = probed
            if api === SiloAPI.shared { SessionConfiguration.shared.record { $0.ratings = probed } }
        }
    }

    func reset() {
        generation &+= 1
        confirmed = nil
    }
}
