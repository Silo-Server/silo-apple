#if os(iOS)
import AVFoundation
import Foundation

/// The AirPlay device chosen outside the player. What plays next goes there:
/// iOS holds the choice, and the player asks for it as it starts.
@MainActor
@Observable
final class AirPlayRoute {
    static let shared = AirPlayRoute()

    struct Device: Equatable {
        let id: String
        /// What the viewer calls it.
        let name: String
    }

    /// Nil while sound and picture are here.
    private(set) var device: Device?
    /// The device as the system's list opened.
    @ObservationIgnored private var deviceBefore: Device?
    @ObservationIgnored private let current: () -> Device?
    @ObservationIgnored private let claim = AetherAudioSessionOwnership.Claim(isHoldingAudio: { false })

    /// Internal for tests, which say what the route is.
    init(current: @escaping () -> Device? = AirPlayRoute.systemDevice) {
        self.current = current
        device = current()
        // The shared one lives as long as the app.
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.device = self.current()
            }
        }
    }

    private static func systemDevice() -> Device? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }
            .map { Device(id: $0.uid, name: $0.portName) }
    }

    /// Whether this device may send a title to an AirPlay TV. The TV takes
    /// it from the server on the regular path, and a Watch Party plays here.
    static var isOffered: Bool {
        DirectConnections.shared.connectionPath != .directOnly && !WatchPartySession.shared.isEngaged
    }

    func listOpened() async {
        await refresh()
        deviceBefore = device
    }

    /// Whether the viewer chose a device in the system's list. Closing it
    /// with the one that was already on chooses nothing.
    func listClosed() async -> Bool {
        await refresh()
        return device != nil && device != deviceBefore
    }

    /// iOS tells the route only to an app with an active audio session. With
    /// nothing playing here this activates one that mixes, so another app's
    /// music goes on, and leaves it to the playback that follows.
    private func refresh() async {
        if current() == nil, AetherAudioSessionOwnership.canReleaseSharedSession(excluding: claim) {
            // Off the main actor: the system can take its time to answer.
            await Task.detached {
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
                try? session.setActive(true)
            }.value
        }
        device = current()
    }
}
#endif
