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

/// Locking captures an exact orientation (including the landscape side);
/// explicit rotation moves that lock without unlocking it. The landscape lock
/// is persisted through `player.orientation_mode`, so a new session starts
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
}

/// Centralized orientation policy for the iOS app and player shell. Playback code
/// should stay unaware of this; the coordinator only manages UIKit masks and
/// scene geometry updates while the full-screen player is visible.
@MainActor
@Observable
final class PlayerOrientationCoordinator {
    static let shared = PlayerOrientationCoordinator()

    /// Browsing is portrait-only on iPhone. iPad keeps every orientation its
    /// Info.plist advertises so the split view and detail deck can rotate.
    static var appDefaultOrientations: UIInterfaceOrientationMask {
        browsingOrientations(isPad: UIDevice.current.userInterfaceIdiom == .pad)
    }

    static func browsingOrientations(isPad: Bool) -> UIInterfaceOrientationMask {
        isPad ? .allButUpsideDown : .portrait
    }

    private var rotationState = PlayerRotationState()
    /// The player that holds the player orientation policy. A Watch Party
    /// selection change replaces the player inside its cover, and the new
    /// player can appear before the outgoing one disappears.
    @ObservationIgnored private weak var activeOwner: AnyObject?
    private(set) var observedOrientation: PlayerScreenOrientation = .portrait
    /// True while the app is running on an iPhone Duo cover display in Tent
    /// posture (hinge partially open with no inner division fold), unlocking
    /// landscape across the app while keeping flat Closed Duo portrait-locked.
    private(set) var allowsTentLandscape = false
    var isPlayerActive: Bool { rotationState.isPlayerActive }
    var isRotationLocked: Bool { rotationState.isLocked }

    var supportedOrientations: UIInterfaceOrientationMask {
        Self.orientationMask(
            isPlayerActive: isPlayerActive,
            lockedOrientation: rotationState.lockedOrientation,
            allowsTentLandscape: allowsTentLandscape
        )
    }

    /// `browsingOrientations` defaults to `appDefaultOrientations`, resolved
    /// in the body: a default argument is evaluated outside the main actor.
    static func orientationMask(
        isPlayerActive: Bool,
        lockedOrientation: UIInterfaceOrientationMask? = nil,
        allowsTentLandscape: Bool = false,
        browsingOrientations: UIInterfaceOrientationMask? = nil
    ) -> UIInterfaceOrientationMask {
        // Info.plist must continue advertising landscape so video and Tent
        // posture can use it. Flat non-player iPhone screens stay portrait.
        if isPlayerActive {
            // Only the separate lock button restricts device-driven rotation.
            return lockedOrientation ?? .allButUpsideDown
        }
        if allowsTentLandscape {
            return .allButUpsideDown
        }
        return browsingOrientations ?? appDefaultOrientations
    }

    static func geometryMask(
        isPlayerActive: Bool,
        preferredOrientation: UIInterfaceOrientationMask?,
        lockedOrientation: UIInterfaceOrientationMask? = nil,
        allowsTentLandscape: Bool = false,
        browsingOrientations: UIInterfaceOrientationMask? = nil
    ) -> UIInterfaceOrientationMask {
        let allowed = orientationMask(
            isPlayerActive: isPlayerActive,
            lockedOrientation: lockedOrientation,
            allowsTentLandscape: allowsTentLandscape,
            browsingOrientations: browsingOrientations
        )
        let requested = preferredOrientation?.intersection(allowed) ?? allowed
        // A queued landscape request cannot rotate a page after video exits.
        return requested.isEmpty ? allowed : requested
    }

    /// Preferred orientation when returning to browsing (video player dismissed
    /// or covered). Preserves the propped device orientation while Tent Mode
    /// allows landscape, and keeps full browsing orientations on covered
    /// presentations (`preferPortrait == false`, e.g., Watch Party on iPad).
    static func nonPlayerPreferredOrientation(
        allowsTentLandscape: Bool,
        deviceOrientation: UIInterfaceOrientationMask,
        preferPortrait: Bool,
        browsingOrientations: UIInterfaceOrientationMask? = nil
    ) -> UIInterfaceOrientationMask {
        if allowsTentLandscape {
            return deviceOrientation
        }
        let defaults = browsingOrientations ?? appDefaultOrientations
        if preferPortrait, defaults.contains(.portrait) {
            return .portrait
        }
        return defaults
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
        let persistedLock = lockLandscape ? preferredLandscapeMask() : nil
        rotationState.activate(lockedOrientation: persistedLock)
        updateOrientationPolicy(preferredOrientation: persistedLock ?? deviceOrientationMask())
    }

    /// An outgoing player that another has already replaced leaves the
    /// policy to its successor.
    func deactivatePlayer(owner: AnyObject) {
        guard activeOwner == nil || activeOwner === owner else { return }
        activeOwner = nil
        rotationState.deactivate()
        updateOrientationPolicy(preferredOrientation: Self.nonPlayerPreferredOrientation(
            allowsTentLandscape: allowsTentLandscape,
            deviceOrientation: deviceOrientationMask(),
            preferPortrait: true
        ))
    }

    /// A browsing panel can cover a retained player without ending playback.
    /// Keep its rotation lock so returning to video restores the same policy.
    func setPlayerCovered(_ covered: Bool) {
        rotationState.setPlayerCovered(covered)
        updateOrientationPolicy(preferredOrientation: isPlayerActive
            ? rotationState.lockedOrientation ?? deviceOrientationMask()
            : Self.nonPlayerPreferredOrientation(
                allowsTentLandscape: allowsTentLandscape,
                deviceOrientation: deviceOrientationMask(),
                preferPortrait: false
            ))
    }

    enum TentLandscapeUpdateAction: Equatable {
        case none
        case requestOrientation(UIInterfaceOrientationMask)
        case notifyControllersOnly
    }

    static func tentLandscapeUpdateAction(
        wasAllowed: Bool,
        isAllowed: Bool,
        requestPortraitOnDisable: Bool,
        isPlayerActive: Bool,
        currentInterfaceOrientation: UIInterfaceOrientation?,
        browsingOrientations: UIInterfaceOrientationMask? = nil
    ) -> TentLandscapeUpdateAction {
        guard !isPlayerActive else { return .none }
        let defaults = browsingOrientations ?? appDefaultOrientations
        let portraitMask: UIInterfaceOrientationMask = defaults.contains(.portrait) ? .portrait : defaults
        if wasAllowed == isAllowed {
            // Closing Tent via an unfolded state stores `false` without
            // requesting portrait; once folded back to a compact browsing
            // axis while still in landscape, still request portrait.
            if !isAllowed,
               requestPortraitOnDisable,
               defaults == .portrait,
               currentInterfaceOrientation?.isLandscape == true {
                return .requestOrientation(portraitMask)
            }
            return .none
        }
        if isAllowed {
            return .requestOrientation(.allButUpsideDown)
        }
        if requestPortraitOnDisable {
            return .requestOrientation(portraitMask)
        }
        return .notifyControllersOnly
    }

    /// Unlocks landscape rotation across the app while an iPhone Duo is propped
    /// in Tent Mode (hinge partially open on the cover display), and restores
    /// portrait when closed flat. Never overrides an active video player's own
    /// orientation policy.
    func setTentLandscapeAllowed(_ allowed: Bool, requestPortraitOnDisable: Bool = true) {
        let wasAllowed = allowsTentLandscape
        allowsTentLandscape = allowed
        switch Self.tentLandscapeUpdateAction(
            wasAllowed: wasAllowed,
            isAllowed: allowed,
            requestPortraitOnDisable: requestPortraitOnDisable,
            isPlayerActive: isPlayerActive,
            currentInterfaceOrientation: currentInterfaceOrientation()
        ) {
        case .none:
            return
        case .requestOrientation(let preferred):
            updateOrientationPolicy(preferredOrientation: preferred)
        case .notifyControllersOnly:
            for scene in activeWindowScenes() {
                for window in scene.windows {
                    guard let rootViewController = window.rootViewController else { continue }
                    notifyOrientationChange(for: rootViewController)
                }
            }
        }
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
        rotationState.manuallyRotate(to: mask)
        updateOrientationPolicy(preferredOrientation: mask)
    }

    func toggleRotationLock() {
        guard isPlayerActive else { return }
        refreshInterfaceOrientation()
        let currentMask = currentInterfaceOrientation().flatMap(Self.exactMask) ?? observedOrientation.mask
        rotationState.toggleLock(at: currentMask)
        persistRotationLock()
        updateOrientationPolicy(preferredOrientation: rotationState.lockedOrientation ?? deviceOrientationMask())
    }

    private func updateOrientationPolicy(preferredOrientation: UIInterfaceOrientationMask) {
        let scenes = activeWindowScenes()
        for scene in scenes {
            for window in scene.windows {
                guard let rootViewController = window.rootViewController else { continue }
                notifyOrientationChange(for: rootViewController)
            }
        }

        let geometryMask = Self.geometryMask(
            isPlayerActive: isPlayerActive,
            preferredOrientation: preferredOrientation,
            lockedOrientation: rotationState.lockedOrientation,
            allowsTentLandscape: allowsTentLandscape
        )
        guard let scene = scenes.first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: geometryMask)) { [weak self] _ in
            guard let self else { return }
            self.refreshInterfaceOrientation()
            for window in scene.windows {
                guard let rootViewController = window.rootViewController else { continue }
                self.notifyOrientationChange(for: rootViewController)
            }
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

// MARK: - App-wide iPhone Duo Tent Mode hinge observer

/// Attaches a window-level `UIHingeInteraction` (iOS 27.1+) so Tent Mode
/// unlocks landscape across the entire app (browsing, detail pages, and audio
/// player) while keeping flat Closed Duo and standard iPhones portrait-locked.
///
/// Tracks posture inside a non-`@Observable` controller so hinge angle updates
/// and live-resize fold geometry never invalidate `ContentView`'s root SwiftUI
/// graph or trigger re-entrant `requestGeometryUpdate` calls mid-rotation.
struct DuoTentOrientationModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var controller = DuoTentOrientationController()

    func body(content: Content) -> some View {
        content
            .background(
                DuoHingeWindowObserver { partiallyOpen in
                    controller.setHingePartiallyOpen(partiallyOpen)
                }
            )
            .onGeometryChange(for: Bool.self) { proxy in
                ActiveFoldDivision.from(proxy) != nil
            } action: { hasFold in
                controller.setHasActiveDivisionFold(hasFold)
            }
            .onChange(of: horizontalSizeClass, initial: true) { _, newValue in
                controller.setSizeClasses(horizontal: newValue, vertical: verticalSizeClass)
            }
            .onChange(of: verticalSizeClass, initial: true) { _, newValue in
                controller.setSizeClasses(horizontal: horizontalSizeClass, vertical: newValue)
            }
    }
}

/// Coalesces hinge, fold-division, and size-class changes off UIKit's
/// synchronous rotation/live-resize callbacks before updating
/// `PlayerOrientationCoordinator`.
@MainActor
private final class DuoTentOrientationController {
    private var isHingePartiallyOpen = false
    private var hasActiveDivisionFold = false
    private var horizontalSizeClass: UserInterfaceSizeClass?
    private var verticalSizeClass: UserInterfaceSizeClass?
    private var pendingUpdateTask: Task<Void, Never>?

    /// Short settle delay when *disabling* Tent landscape so transient
    /// mid-unfold or mid-fold frames never issue a competing `.portrait`
    /// geometry update while UIKit is animating a display switch.
    private static let disableSettleDelay: Duration = .milliseconds(120)

    func setHingePartiallyOpen(_ partiallyOpen: Bool) {
        guard isHingePartiallyOpen != partiallyOpen else { return }
        isHingePartiallyOpen = partiallyOpen
        scheduleApply()
    }

    func setHasActiveDivisionFold(_ hasFold: Bool) {
        guard hasActiveDivisionFold != hasFold else { return }
        hasActiveDivisionFold = hasFold
        scheduleApply()
    }

    func setSizeClasses(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?
    ) {
        guard horizontalSizeClass != horizontal || verticalSizeClass != vertical else { return }
        horizontalSizeClass = horizontal
        verticalSizeClass = vertical
        scheduleApply()
    }

    private func scheduleApply() {
        pendingUpdateTask?.cancel()
        let allowed = AudioFullPlayerLayout.allowsTentLandscape(
            isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone && !ProcessInfo.processInfo.isiOSAppOnMac,
            isHingePartiallyOpen: isHingePartiallyOpen,
            hasActiveDivisionFold: hasActiveDivisionFold,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass
        )
        let hasCompactAxis = horizontalSizeClass == .compact || verticalSizeClass == .compact
        pendingUpdateTask = Task { @MainActor [weak self] in
            if allowed {
                await Task.yield()
            } else {
                try? await Task.sleep(for: Self.disableSettleDelay)
            }
            guard !Task.isCancelled, self != nil else { return }
            PlayerOrientationCoordinator.shared.setTentLandscapeAllowed(
                allowed,
                requestPortraitOnDisable: hasCompactAxis
            )
        }
    }

    deinit {
        pendingUpdateTask?.cancel()
    }
}

private struct DuoHingeWindowObserver: UIViewRepresentable {
    let onPartiallyOpenChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPartiallyOpenChanged: onPartiallyOpenChanged)
    }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.onPartiallyOpenChanged = onPartiallyOpenChanged
        if let window = uiView.window {
            context.coordinator.attach(to: window)
        }
    }

    static func dismantleUIView(_ uiView: ObserverView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class ObserverView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window {
                onWindowChange?(window)
            }
        }
    }

    @MainActor
    final class Coordinator {
        var onPartiallyOpenChanged: (Bool) -> Void
        private var lastPartiallyOpen: Bool?
        private weak var attachedWindow: UIWindow?
        #if canImport(SwiftUICore, _version: 8.0.85)
        private var interactionStorage: AnyObject?
        #endif

        init(onPartiallyOpenChanged: @escaping (Bool) -> Void) {
            self.onPartiallyOpenChanged = onPartiallyOpenChanged
        }

        func attach(to window: UIWindow?) {
            #if canImport(SwiftUICore, _version: 8.0.85)
            guard #available(iOS 27.1, *), let window else { return }
            if attachedWindow === window, interactionStorage != nil { return }
            detach()
            let interaction = UIHingeInteraction { [weak self] _, update in
                guard let self else { return }
                let partiallyOpen = update.hinge?.status == .partiallyOpen
                if self.lastPartiallyOpen != partiallyOpen {
                    self.lastPartiallyOpen = partiallyOpen
                    DispatchQueue.main.async { [weak self] in
                        self?.onPartiallyOpenChanged(partiallyOpen)
                    }
                }
            }
            attachedWindow = window
            interactionStorage = interaction
            window.addInteraction(interaction)
            #endif
        }

        func detach() {
            #if canImport(SwiftUICore, _version: 8.0.85)
            guard #available(iOS 27.1, *),
                  let window = attachedWindow,
                  let interaction = interactionStorage as? UIHingeInteraction else {
                attachedWindow = nil
                interactionStorage = nil
                return
            }
            window.removeInteraction(interaction)
            attachedWindow = nil
            interactionStorage = nil
            #endif
        }
    }
}
#endif
