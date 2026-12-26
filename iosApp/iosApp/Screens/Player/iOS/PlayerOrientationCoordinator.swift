#if os(iOS)
import Observation
import SwiftUI
import UIKit

/// SwiftUI app delegate bridge used only so UIKit asks our shared coordinator
/// which orientations are currently allowed.
final class SiloAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        PlayerOrientationCoordinator.shared.supportedOrientations
    }
}

enum PlayerScreenOrientation: Equatable {
    case portrait
    case landscape

    init?(interfaceOrientation: UIInterfaceOrientation) {
        if interfaceOrientation.isLandscape { self = .landscape }
        else if interfaceOrientation.isPortrait { self = .portrait }
        else { return nil }
    }

    var toggled: Self { self == .portrait ? .landscape : .portrait }
    /// Accessibility label of the rotate button that turns the screen to
    /// this orientation.
    var rotateToLabel: LocalizedStringResource {
        self == .portrait ? .playerOrientationRotateToPortrait : .playerOrientationRotateToLandscape
    }
    var mask: UIInterfaceOrientationMask { self == .portrait ? .portrait : .landscape }
}

/// Only drags that start on the video can change the Live TV layout.
enum LiveTVPictureSwipe {
    case expand, shrink, dock

    init?(translation: CGSize, fullScreen: Bool) {
        let dy = translation.height
        guard abs(dy) >= 64, abs(dy) > 1.25 * abs(translation.width) else { return nil }
        if dy < 0 {
            guard !fullScreen else { return nil }
            self = .expand
        } else {
            self = fullScreen ? .shrink : .dock
        }
    }
}

/// Locking captures an exact orientation (including the landscape side, except
/// on iPhone Duo, see `PlayerOrientationCoordinator.lockMask`); explicit
/// rotation moves that lock without unlocking it. The landscape lock is
/// persisted through `player.orientation_mode`, so a new session starts
/// locked when the last one was.
struct PlayerRotationState {
    private var isPlayerPresented = false
    private var isPlayerCovered = false
    var isPlayerActive: Bool { isPlayerPresented && !isPlayerCovered }
    private(set) var lockedOrientation: UIInterfaceOrientationMask?
    var isLocked: Bool { lockedOrientation != nil }

    mutating func activate(lockedOrientation: UIInterfaceOrientationMask? = nil) {
        isPlayerPresented = true
        isPlayerCovered = false
        self.lockedOrientation = lockedOrientation
    }

    /// The persisted mode this state maps to: locked to a landscape side is
    /// `landscapeLocked`; unlocked is `rotateFreely`. A portrait lock has no
    /// remote representation and leaves the stored mode unchanged.
    var persistedOrientationMode: PlayerOrientationMode? {
        guard let lockedOrientation else { return .rotateFreely }
        return lockedOrientation.isSubset(of: .landscape) ? .landscapeLocked : nil
    }

    mutating func deactivate() {
        isPlayerPresented = false
        isPlayerCovered = false
        lockedOrientation = nil
    }

    mutating func setPlayerCovered(_ covered: Bool) {
        guard isPlayerPresented else { return }
        isPlayerCovered = covered
    }

    mutating func toggleLock(at orientation: UIInterfaceOrientationMask) {
        guard isPlayerActive else { return }
        lockedOrientation = isLocked ? nil : orientation
    }

    mutating func manuallyRotate(to orientation: UIInterfaceOrientationMask) {
        guard isPlayerActive, isLocked else { return }
        lockedOrientation = orientation
    }

    /// A player can open before iOS reports the hinge. Its lock, held through
    /// a covering panel too, then widens as one taken afterwards would.
    mutating func hingeDetected() {
        lockedOrientation = lockedOrientation.map {
            PlayerOrientationCoordinator.lockMask(at: $0, hasHinge: true)
        }
    }
}

/// Centralized orientation policy for the iOS app and player shell. Playback code
/// should stay unaware of this; the coordinator only manages UIKit masks and
/// scene geometry updates while the full-screen player is visible.
@MainActor
@Observable
final class PlayerOrientationCoordinator {
    static let shared = PlayerOrientationCoordinator()

    /// Browsing is portrait-only on iPhone. iPhone Duo rotates in every pose,
    /// and iPad rotates so the split view and detail deck can. Neither turns
    /// upside down.
    static func browsingOrientations(isPad: Bool, hasHinge: Bool) -> UIInterfaceOrientationMask {
        isPad || hasHinge ? .allButUpsideDown : .portrait
    }

    private var browsingOrientations: UIInterfaceOrientationMask {
        Self.browsingOrientations(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            hasHinge: hasHinge
        )
    }

    private var rotationState = PlayerRotationState()
    /// The player that holds the player orientation policy. A Watch Party
    /// selection change replaces the player inside its cover, and the new
    /// player can appear before the outgoing one disappears.
    @ObservationIgnored private weak var activeOwner: AnyObject?
    private(set) var observedOrientation: PlayerScreenOrientation = .portrait
    /// True once iOS has reported a hinge, which only iPhone Duo has. Never
    /// goes back to false: the hinge reads nil whenever its observer is between
    /// windows.
    ///
    /// Tent posture can't be told apart from a closed phone by status: the
    /// cover display reports `.closed` at every hinge angle.
    private(set) var hasHinge = false
    var isPlayerActive: Bool { rotationState.isPlayerActive }
    var isRotationLocked: Bool { rotationState.isLocked }

    var supportedOrientations: UIInterfaceOrientationMask {
        Self.orientationMask(
            isPlayerActive: isPlayerActive,
            lockedOrientation: rotationState.lockedOrientation,
            browsingOrientations: browsingOrientations
        )
    }

    static func orientationMask(
        isPlayerActive: Bool,
        lockedOrientation: UIInterfaceOrientationMask? = nil,
        browsingOrientations: UIInterfaceOrientationMask
    ) -> UIInterfaceOrientationMask {
        // Info.plist must continue advertising landscape so video and iPhone
        // Duo can use it. Other iPhones' non-player screens stay portrait.
        // Only the separate lock button restricts device-driven rotation.
        isPlayerActive ? lockedOrientation ?? .allButUpsideDown : browsingOrientations
    }

    static func geometryMask(
        isPlayerActive: Bool,
        preferredOrientation: UIInterfaceOrientationMask?,
        lockedOrientation: UIInterfaceOrientationMask? = nil,
        browsingOrientations: UIInterfaceOrientationMask
    ) -> UIInterfaceOrientationMask {
        let allowed = orientationMask(
            isPlayerActive: isPlayerActive,
            lockedOrientation: lockedOrientation,
            browsingOrientations: browsingOrientations
        )
        let requested = preferredOrientation?.intersection(allowed) ?? allowed
        // A queued landscape request cannot rotate a page after video exits.
        return requested.isEmpty ? allowed : requested
    }

    /// The orientations a lock taken at `orientation` allows. Standing iPhone
    /// Duo up as a tent puts its hinge on top, which can be the opposite
    /// landscape side from the one the video started on, so a landscape lock
    /// there allows both sides.
    nonisolated static func lockMask(
        at orientation: UIInterfaceOrientationMask,
        hasHinge: Bool
    ) -> UIInterfaceOrientationMask {
        hasHinge && orientation.isSubset(of: .landscape) ? .landscape : orientation
    }

    /// Preferred orientation when returning to browsing (video player dismissed
    /// or covered). Phones that browse only in portrait go back to it. iPhone
    /// Duo, and covered presentations (`preferPortrait == false`, e.g., Watch
    /// Party on iPad), leave the choice to iOS.
    static func nonPlayerPreferredOrientation(
        hasHinge: Bool,
        preferPortrait: Bool,
        browsingOrientations: UIInterfaceOrientationMask
    ) -> UIInterfaceOrientationMask {
        preferPortrait && !hasHinge ? .portrait : browsingOrientations
    }

    private init() {}

    func activatePlayer(owner: AnyObject) {
        activeOwner = owner
        refreshInterfaceOrientation()
        // `player.orientation_mode` is the remote-persisted lock. Landscape
        // locked means the session opens locked to the preferred landscape
        // side; rotate freely means the lock starts off.
        // This app supports iPad multitasking. Leave the scene free to follow
        // iPadOS without changing the viewer's saved phone preference.
        let lockLandscape = UIDevice.current.userInterfaceIdiom == .phone
            && PlayerSettings.shared.playerOrientationMode.isLandscapeLocked
        let landscapeSide = lockLandscape ? preferredLandscapeMask() : nil
        rotationState.activate(lockedOrientation: landscapeSide.map(lockMask))
        updateOrientationPolicy(preferredOrientation: landscapeSide ?? deviceOrientationMask())
    }

    /// Live channels have a portrait guide under the picture. Rotating this
    /// surface must not change the viewer's lock for movies and episodes.
    func activateLivePlayer(owner: AnyObject) {
        activeOwner = owner
        refreshInterfaceOrientation()
        rotationState.activate()
        updateOrientationPolicy(preferredOrientation: deviceOrientationMask())
    }

    func rotateLivePlayer() {
        guard isPlayerActive else { return }
        refreshInterfaceOrientation()
        let target = nextPlayerOrientation
        updateOrientationPolicy(preferredOrientation: target == .landscape ? preferredLandscapeMask() : .portrait)
    }

    /// An outgoing player that another has already replaced leaves the
    /// policy to its successor.
    func deactivatePlayer(owner: AnyObject) {
        guard activeOwner == nil || activeOwner === owner else { return }
        activeOwner = nil
        rotationState.deactivate()
        updateOrientationPolicy(preferredOrientation: browsingPreferredOrientation(preferPortrait: true))
    }

    /// A browsing panel can cover a retained player without ending playback.
    /// Keep its rotation lock so returning to video restores the same policy.
    func setPlayerCovered(_ covered: Bool) {
        rotationState.setPlayerCovered(covered)
        updateOrientationPolicy(preferredOrientation: isPlayerActive
            ? rotationState.lockedOrientation ?? deviceOrientationMask()
            : browsingPreferredOrientation(preferPortrait: false))
    }

    private func browsingPreferredOrientation(preferPortrait: Bool) -> UIInterfaceOrientationMask {
        Self.nonPlayerPreferredOrientation(
            hasHinge: hasHinge,
            preferPortrait: preferPortrait,
            browsingOrientations: browsingOrientations
        )
    }

    /// Unlocks landscape for the whole app. UIKit turns the interface to match
    /// the device by itself once the controllers report the wider mask.
    func hingeDetected() {
        guard !hasHinge else { return }
        hasHinge = true
        rotationState.hingeDetected()
        for scene in activeWindowScenes() {
            notifyOrientationChange(in: scene)
        }
    }

    private func lockMask(at orientation: UIInterfaceOrientationMask) -> UIInterfaceOrientationMask {
        Self.lockMask(at: orientation, hasHinge: hasHinge)
    }

    /// Write the lock back to `player.orientation_mode` so it survives the
    /// session and stays aligned with Android and the settings contract.
    private func persistRotationLock() {
        guard let mode = rotationState.persistedOrientationMode,
              PlayerSettings.shared.playerOrientationMode != mode else { return }
        PlayerSettings.shared.setPlayerOrientationMode(mode)
    }

    var nextPlayerOrientation: PlayerScreenOrientation {
        observedOrientation.toggled
    }

    func refreshInterfaceOrientation() {
        guard let current = currentInterfaceOrientation(),
              let orientation = PlayerScreenOrientation(interfaceOrientation: current) else { return }
        observedOrientation = orientation
    }

    /// Read the real interface orientation for every tap. Explicit rotation
    /// works with the lock on or off, without touching the video session.
    func togglePlayerOrientation() {
        guard isPlayerActive else { return }
        refreshInterfaceOrientation()
        let target = nextPlayerOrientation
        let mask: UIInterfaceOrientationMask = target == .landscape ? preferredLandscapeMask() : .portrait
        // An explicit turn moves a session lock without writing a new
        // preference. Only toggling the lock changes the saved mode.
        rotationState.manuallyRotate(to: lockMask(at: mask))
        updateOrientationPolicy(preferredOrientation: mask)
    }

    func toggleRotationLock() {
        guard isPlayerActive else { return }
        refreshInterfaceOrientation()
        let currentMask = currentInterfaceOrientation().flatMap(Self.exactMask) ?? observedOrientation.mask
        rotationState.toggleLock(at: lockMask(at: currentMask))
        persistRotationLock()
        updateOrientationPolicy(preferredOrientation: rotationState.lockedOrientation ?? deviceOrientationMask())
    }

    private func updateOrientationPolicy(preferredOrientation: UIInterfaceOrientationMask) {
        let scenes = activeWindowScenes()
        for scene in scenes {
            notifyOrientationChange(in: scene)
        }

        let geometryMask = Self.geometryMask(
            isPlayerActive: isPlayerActive,
            preferredOrientation: preferredOrientation,
            lockedOrientation: rotationState.lockedOrientation,
            browsingOrientations: browsingOrientations
        )
        guard let scene = scenes.first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: geometryMask)) { [weak self] _ in
            guard let self else { return }
            self.refreshInterfaceOrientation()
            self.notifyOrientationChange(in: scene)
        }
    }

    private func notifyOrientationChange(in scene: UIWindowScene) {
        for window in scene.windows {
            guard let rootViewController = window.rootViewController else { continue }
            notifyOrientationChange(for: rootViewController)
        }
    }

    private func notifyOrientationChange(for viewController: UIViewController) {
        viewController.setNeedsUpdateOfSupportedInterfaceOrientations()
        if let navigationController = viewController as? UINavigationController {
            navigationController.visibleViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if let tabBarController = viewController as? UITabBarController {
            tabBarController.selectedViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if let presentedViewController = viewController.presentedViewController {
            notifyOrientationChange(for: presentedViewController)
        }
        for child in viewController.children {
            notifyOrientationChange(for: child)
        }
    }

    private func activeWindowScenes() -> [UIWindowScene] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter {
                $0.activationState == .foregroundActive
                    || $0.activationState == .foregroundInactive
            }
    }

    private func preferredLandscapeMask() -> UIInterfaceOrientationMask {
        if let interfaceOrientation = currentInterfaceOrientation() {
            switch interfaceOrientation {
            case .landscapeLeft:
                return .landscapeLeft
            case .landscapeRight:
                return .landscapeRight
            default:
                break
            }
        }

        switch UIDevice.current.orientation {
        case .landscapeLeft:
            return .landscapeRight
        case .landscapeRight:
            return .landscapeLeft
        default:
            return .landscapeRight
        }
    }

    private static func exactMask(for orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask? {
        switch orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }

    private func deviceOrientationMask() -> UIInterfaceOrientationMask {
        // iOS places iPhone Duo's interface by its hinge as well as by how it
        // is held, so leave the choice to iOS.
        if hasHinge { return .allButUpsideDown }
        switch UIDevice.current.orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return currentInterfaceOrientation().flatMap(Self.exactMask) ?? .portrait
        }
    }

    private func currentInterfaceOrientation() -> UIInterfaceOrientation? {
        activeWindowScenes()
            .map(\.effectiveGeometry.interfaceOrientation)
            .first(where: { $0 != .unknown })
    }
}

// MARK: - iPhone Duo hinge detection

extension View {
    /// Attach at the app root. Reports iPhone Duo to
    /// `PlayerOrientationCoordinator`, which unlocks landscape in every pose.
    func unlocksLandscapeOnHingedPhone() -> some View {
        background(HingeDetector())
    }
}

private struct HingeDetector: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        #if canImport(SwiftUICore, _version: 8.0.85)
        // The handler runs with the current hinge once the view is in a window.
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            view.addInteraction(UIHingeInteraction { _, update in
                guard update.hinge != nil else { return }
                // Off UIKit's own callback, which can arrive during a layout.
                DispatchQueue.main.async {
                    PlayerOrientationCoordinator.shared.hingeDetected()
                }
            })
        }
        #endif
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
