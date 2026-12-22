import Foundation
import SiloDirect

/// Keeps a Direct connections client's engine running for as long as the app
/// is in use and Direct is usable, so that whatever needs the direct path
/// finds it up.
///
/// This is the one place that knows how that is done. The bundle has no call
/// for it: its engine runs on demand, and the demand an app can register is a
/// report of intent (contract v1 in the silo-direct repository, step 5), a
/// detail page opening or a play being committed. So the hold is those two
/// reports, made again every ``renewal``:
///
/// - `play` holds the engine for 30 s from each report (`CommittedTTL` in
///   the bundle's engine), which the next report renews.
/// - `detail` holds it for one minute, and a report inside that minute does
///   not renew it. It is what keeps the engine through a regular plan's
///   open, which ends the hold of a `play` report.
///
/// The two do not cover every moment. A `detail` hold that ran out is made
/// again only at the next renewal, up to ``renewal`` later, and until then
/// `play` holds the engine alone. A regular plan that opens in that window
/// stops the engine. ``regularPlanOpened()`` starts it again at once, and it
/// has its path back some seconds later.
///
/// Neither report carries media, opens a plan or enrolls a device that is
/// enrolled. The bundle still stops the engine when the app leaves the
/// foreground and on a network that blocks UDP, and it lets the engine go
/// within a minute of the last report.
///
/// When the bundle has a call that says the app is open, this type makes
/// that call instead, and nothing else changes.
@MainActor
final class DirectEngineLifetime {
    /// How often the hold is renewed. The Android app uses the same.
    nonisolated static let renewal: Duration = .seconds(10)

    private let engine: any DirectConnectionsEngine
    private let isWanted: @MainActor () async -> Bool
    private var round: Task<Void, Never>?

    /// `isWanted` says whether the engine should be up now. It is asked at
    /// every renewal.
    init(engine: any DirectConnectionsEngine, every renewal: Duration,
         sleep: @escaping @Sendable (Duration) async throws -> Void,
         isWanted: @escaping @MainActor () async -> Bool) {
        self.engine = engine
        self.isWanted = isWanted
        round = Task { [weak self] in
            // Ends with the object as well as with `end()`, and holds the
            // object only while it reports.
            while !Task.isCancelled, await self?.renew() != nil {
                guard (try? await sleep(renewal)) != nil else { return }
            }
        }
    }

    /// Holds the engine up now, when it is wanted, without waiting for the
    /// next renewal: for the moment the app returns or Direct becomes usable.
    func renew() async {
        guard await isWanted() else { return }
        await engine.noteIntent(.detail)
        await engine.noteIntent(.play)
    }

    /// A regular plan opened on the client, which ends the hold of a `play`
    /// report and so can stop the engine (see above).
    func regularPlanOpened() async {
        await renew()
    }

    /// Ends the hold. The bundle lets the engine go when the last report runs
    /// out.
    func end() {
        round?.cancel()
        round = nil
    }
}
