#if os(iOS)
import AVFoundation
import Foundation

/// The AirPlay device chosen outside the player. What plays next goes there:
/// iOS holds the choice, and the player asks for it as it starts.
@MainActor
@Observable
final class AirPlayRoute {
    static let shared = AirPlayRoute()

    /// What the viewer calls the device. Nil while sound and picture are here.
    private(set) var name: String?
    @ObservationIgnored private let claim = AetherAudioSessionOwnership.Claim(isHoldingAudio: { false })

    private init() {
        name = PlayerViewModel.airPlayRouteName
        // For the app's whole life, as this object is.
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.name = PlayerViewModel.airPlayRouteName }
        }
    }

    /// Whether this device may send a title to an AirPlay TV. The TV takes
    /// it from the server on the regular path, and a Watch Party plays here.
    static var isOffered: Bool {
        DirectConnections.shared.connectionPath != .directOnly && !WatchPartySession.shared.isEngaged
    }

    /// Reads the route after the system's list closed.
    ///
    /// iOS tells the route only to an app with an active audio session. With
    /// nothing playing here this activates one that mixes, so another app's
    /// music goes on, and leaves it to the playback that follows.
    func refresh() async {
        if PlayerViewModel.airPlayRouteName == nil,
           AetherAudioSessionOwnership.canReleaseSharedSession(excluding: claim) {
            // Off the main actor: the system can take its time to answer.
            await Task.detached {
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
                try? session.setActive(true)
            }.value
        }
        name = PlayerViewModel.airPlayRouteName
    }
}
#endif
