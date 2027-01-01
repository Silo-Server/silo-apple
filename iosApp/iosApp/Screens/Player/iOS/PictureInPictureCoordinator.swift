#if os(iOS)
import AetherEngine
import AVFoundation
import AVKit
import Combine
import CoreMedia
import Observation
import OSLog

/// Owns the system Picture in Picture controller for the active Aether session.
///
/// Aether can change its rendering route at runtime. Native routes expose an
/// `AVPlayerLayer`; software routes expose a `SoftwarePiPSource` backed by an
/// `AVSampleBufferDisplayLayer`. This coordinator follows both sources and
/// keeps the active PiP controller alive across same-route reload seams.
@MainActor
@Observable
final class PictureInPictureCoordinator {
    static let shared = PictureInPictureCoordinator()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "PictureInPicture"
    )

    /// True while the current source is ready for AVKit to start PiP.
    private(set) var isPossible = false
    /// True between AVKit's did-start and did-stop callbacks.
    private(set) var isActive = false
    /// True after will-start until the start succeeds or fails.
    private(set) var isTransitioning = false
    /// True when Aether currently exposes either a native or software PiP source.
    private(set) var hasSource = false
    /// Stable external-picture state, including AirPlay's transient item-reload gap.
    private(set) var isExternalPlaybackActive = false
    /// Advances each time PiP starts from the player's own control: once the
    /// window has lifted off a live channel, and once it stands for a film.
    /// AVKit's stock player closes its full-screen interface at that moment;
    /// the player presentation observes this to do the same while the session
    /// plays on in the PiP window. Automatic PiP on backgrounding leaves it alone.
    private(set) var controlStartToken = 0
    /// The full-screen player closes while the window still moves off it.
    private(set) var isLeavingPlayer = false

    /// True while PiP owns, or is about to own, playback.
    var isEngaged: Bool { isActive || isTransitioning }
    var isSupported: Bool { Self.deviceSupportsPictureInPicture }
    /// A device capability, so it is read once rather than on every view update.
    private static let deviceSupportsPictureInPicture = AVPictureInPictureController.isPictureInPictureSupported()

    /// Why a Picture in Picture start did not happen, for a host that wants to
    /// tell the user instead of leaving a tapped button looking inert.
    enum StartFailure {
        /// AVKit rejected the start outright.
        case failed(Error)
        /// The source is not ready for a start yet (`isPictureInPicturePossible`
        /// is still false).
        case notReady
    }

    private enum SourceKind {
        case native
        case software
    }

    @ObservationIgnored private weak var engine: AetherEngine?
    @ObservationIgnored private weak var lifecycleOwner: AnyObject?
    /// Keeps the player presentation alive only while AVKit is taking over its
    /// media graph. The normal owner reference stays weak so an idle
    /// coordinator can never strand a dismissed player.
    @ObservationIgnored private var engagedOwner: AnyObject?
    @ObservationIgnored private weak var currentPlayer: AVPlayer?
    @ObservationIgnored private weak var attachedLayer: AVPlayerLayer?
    @ObservationIgnored private var softwareSource: SoftwarePiPSource?
    @ObservationIgnored private var sourceKind: SourceKind?
    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private var controllerGeneration: UInt64 = 0
    @ObservationIgnored private var possibleObservation: NSKeyValueObservation?
    @ObservationIgnored private var externalPlaybackObservation: NSKeyValueObservation?
    @ObservationIgnored private var routeChangeObserver: NSObjectProtocol?
    @ObservationIgnored private var delegateProxy: DelegateProxy?
    @ObservationIgnored private var subscriptions: Set<AnyCancellable> = []
    @ObservationIgnored private var onEngagementEnded: (() -> Void)?
    /// Asked to put the full-screen player back on screen when AVKit's restore
    /// control is used. Answering `false` means no surface can come back, which
    /// must end the engagement rather than leave playback running headless.
    @ObservationIgnored private var onRestoreUserInterface: ((@escaping (Bool) -> Void) -> Void)?
    /// Surfaces a start that never happened. AVKit reports both cases only to
    /// the delegate, so without this the user sees a button that does nothing.
    @ObservationIgnored private var onStartFailure: ((StartFailure) -> Void)?
    @ObservationIgnored private var isRestoringUserInterface = false
    /// The pending start came from `toggle()` rather than automatic PiP.
    @ObservationIgnored var isStartingFromControl = false
    @ObservationIgnored private var placeholderWatch: Task<Void, Never>?
    /// A source disappeared while PiP was engaged. Re-read Aether when PiP stops.
    @ObservationIgnored private var pendingRebind = false
    /// A backend-class transition cannot reuse the active controller safely.
    @ObservationIgnored var shouldStopForSourceChange = false
    /// The app came back to its on-screen player while PiP was still starting.
    @ObservationIgnored private var shouldStopForForegroundReturn = false
    /// Offer no skips in the window. A scheduled channel must not be moved
    /// past the point it has reached, and AVKit seeks without asking.
    @ObservationIgnored private var playsLinearly = false

    private init() {}

    /// Bind the coordinator to one Aether session. Repeated calls for the same
    /// owner/engine are idempotent; a new owner fully releases the previous graph.
    func bind(
        engine: AetherEngine,
        owner: AnyObject,
        onEngagementEnded: (() -> Void)? = nil,
        onRestoreUserInterface: ((@escaping (Bool) -> Void) -> Void)? = nil,
        onStartFailure: ((StartFailure) -> Void)? = nil
    ) {
        // AVKit native transport bypasses the room authority boundary.
        // Keep the prototype off both native and software PiP until qualified.
        if let player = owner as? PlayerViewModel, player.isWatchPartyPlayback {
            endSession(owner: owner)
            return
        }
        if self.engine === engine, lifecycleOwner === owner {
            if let onEngagementEnded {
                self.onEngagementEnded = onEngagementEnded
            }
            if let onRestoreUserInterface {
                self.onRestoreUserInterface = onRestoreUserInterface
            }
            if let onStartFailure {
                self.onStartFailure = onStartFailure
            }
            updateSkips(for: owner)
            adoptCurrentEngineSource()
            refreshExternalPlaybackState()
            return
        }

        let isSameOwner = lifecycleOwner === owner
        let retainedEngagementHandler = isSameOwner
            ? (onEngagementEnded ?? self.onEngagementEnded)
            : onEngagementEnded
        let retainedRestoreHandler = isSameOwner
            ? (onRestoreUserInterface ?? self.onRestoreUserInterface)
            : onRestoreUserInterface
        let retainedStartFailureHandler = isSameOwner
            ? (onStartFailure ?? self.onStartFailure)
            : onStartFailure
        // The outgoing session keeps its engagement only when the same owner is
        // rebinding a replacement engine; a genuinely new owner has to have its
        // deferred cleanup run here, because the delegate that would have run it
        // is detached below.
        tearDownBoundSession(continuingOwner: owner)

        self.engine = engine
        lifecycleOwner = owner
        playsLinearly = Self.playsLinearly(owner)
        self.onEngagementEnded = retainedEngagementHandler
        self.onRestoreUserInterface = retainedRestoreHandler
        self.onStartFailure = retainedStartFailureHandler

        engine.$currentAVPlayer
            .sink { [weak self, weak engine] player in
                // Aether publishes this MainActor-isolated state synchronously.
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.receiveNativePlayer(player)
                }
            }
            .store(in: &subscriptions)

        // The native host and its layer survive item handovers. Observe the
        // separately published item seam so external-route and native-subtitle
        // ownership are re-applied to the replacement without rebuilding PiP.
        engine.$currentAVPlayerItem
            .sink { [weak self, weak engine] _ in
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.adoptCurrentEngineSource()
                    self.refreshExternalPlaybackState()
                }
            }
            .store(in: &subscriptions)

        engine.$softwarePiPSource
            .sink { [weak self, weak engine] source in
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.receiveSoftwareSource(source)
                }
            }
            .store(in: &subscriptions)

        // A track can change while video is already in PiP or on an external
        // display. Re-assert native ownership after both the selection and the
        // native rendition table settle so the newly selected track, rather
        // than the previous ordinal, is rendered by AVKit/the receiver.
        engine.$activeSubtitleTrackIndex
            .sink { [weak self, weak engine] _ in
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.syncNativeSubtitleRendering()
                }
            }
            .store(in: &subscriptions)

        engine.$nativeSubtitleTracks
            .sink { [weak self, weak engine] _ in
                MainActor.assumeIsolated {
                    guard let self, let engine, self.engine === engine else { return }
                    self.syncNativeSubtitleRendering()
                }
            }
            .store(in: &subscriptions)

        // Aether publishes the host/layer before it commits the effective
        // route at the end of a load. The route edge is therefore the final
        // opportunity to apply loopback-native subtitle ownership after a
        // same-player item handover.
        engine.$videoRoute
            .sink { [weak self, weak engine] route in
                MainActor.assumeIsolated {
                    guard route == .loopback,
                          let self, let engine, self.engine === engine else { return }
                    self.syncNativeSubtitleRendering()
                }
            }
            .store(in: &subscriptions)

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshExternalPlaybackState()
            }
        }

        adoptCurrentEngineSource()
        refreshExternalPlaybackState()
    }

    /// One player shows one live channel after another, each with its own
    /// rewind, and has none while other rooms play along.
    private func updateSkips(for owner: AnyObject) {
        let isLinear = Self.playsLinearly(owner)
        guard playsLinearly != isLinear else { return }
        playsLinearly = isLinear
        controller?.requiresLinearPlayback = isLinear
    }

    private static func playsLinearly(_ owner: AnyObject) -> Bool {
        if let stream = owner as? LiveTVStreamPlayer { return !stream.keepsRewind || stream.isShared }
        return (owner as? PlayerViewModel)?.isLiveChannelPlayback == true
    }

    /// Bind a player that Aether does not run: a live channel's own
    /// `AVPlayer` and the one layer that shows it.
    func bind(
        layer: AVPlayerLayer,
        owner: AnyObject,
        onEngagementEnded: @escaping () -> Void,
        onRestoreUserInterface: @escaping (@escaping (Bool) -> Void) -> Void
    ) {
        guard lifecycleOwner !== owner else { return updateSkips(for: owner) }
        tearDownBoundSession(continuingOwner: owner)
        lifecycleOwner = owner
        playsLinearly = false
        self.onEngagementEnded = onEngagementEnded
        self.onRestoreUserInterface = onRestoreUserInterface
        receiveNativePlayer(layer.player)
        bindNativeLayer(layer)
    }

    /// Owner-keyed teardown prevents an outgoing view from releasing a newer
    /// session's controller during overlapping SwiftUI presentation lifecycles.
    func endSession(owner: AnyObject) {
        guard lifecycleOwner === owner else {
            Self.logger.info("Skipping PiP teardown; another session owns the coordinator")
            return
        }
        tearDownBoundSession(continuingOwner: nil)
    }

    /// End whatever session is bound, regardless of which owner holds it,
    /// because the app crossed an identity boundary — sign-out, server or
    /// profile switch, or a cleared session.
    ///
    /// Ordinary teardown is owner-keyed and driven by the player's
    /// disappearance, which deliberately defers `cleanup()` while PiP is
    /// engaged. An identity change tears the authenticated view hierarchy down
    /// on that same deferred path, so without this the previous identity's
    /// engine, server playback session, and PiP window all survive into the
    /// next one. `tearDownBoundSession` runs the engaged owner's deferred
    /// cleanup synchronously, which is what stops the engine and closes the
    /// session.
    func endSessionForIdentityChange() {
        guard lifecycleOwner != nil || engagedOwner != nil else { return }
        Self.logger.info("Ending the PiP session for an identity boundary")
        tearDownBoundSession(continuingOwner: nil)
    }

    /// Entry point for the shared auth paths, which are not statically
    /// isolated to the main actor. The hop is safe in either order relative to
    /// the player's own disappearance: whichever runs second finds the
    /// engagement already ended.
    nonisolated static func endEngagedSessionForIdentityChange() {
        Task { @MainActor in
            shared.endSessionForIdentityChange()
        }
    }

    func ownsEngagedSession(_ owner: AnyObject) -> Bool {
        lifecycleOwner === owner && isEngaged
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive || isActive {
            controller.stopPictureInPicture()
        } else {
            guard controller.isPictureInPicturePossible else {
                Self.logger.info("PiP start ignored; not possible yet")
                onStartFailure?(.notReady)
                return
            }
            isStartingFromControl = true
            controller.startPictureInPicture()
        }
    }

    /// What to do with PiP when the app returns to the foreground while the
    /// full-screen player that owns it is still presented.
    enum ForegroundReturnAction: Equatable {
        case none
        case stop
        /// AVKit cannot stop a window that has not finished starting; stop it
        /// from the did-start callback instead.
        case stopOnceStarted
    }

    /// Automatic PiP from inline playback leaves the player cover in place, so
    /// returning to the app puts the source layer back on screen. AVKit does
    /// not end PiP for a custom player layer or sample-buffer source on its
    /// own: the window stays up, empty, over the inline video until the
    /// player closes. Stop it so AVKit restores into the player that is
    /// already showing. A session that moved to PiP from the player's own
    /// control has no presented player, so it never reaches this and keeps
    /// playing in the window while the user browses.
    static func foregroundReturnAction(
        ownsSession: Bool,
        isActive: Bool,
        isTransitioning: Bool
    ) -> ForegroundReturnAction {
        guard ownsSession else { return .none }
        if isActive { return .stop }
        if isTransitioning { return .stopOnceStarted }
        return .none
    }

    /// The app became active again with `owner`'s full-screen player presented.
    func stopForReturnToPresentedPlayer(owner: AnyObject) {
        let action = Self.foregroundReturnAction(
            ownsSession: lifecycleOwner === owner && controller != nil,
            isActive: isActive || controller?.isPictureInPictureActive == true,
            // A start from the player's own control closes this cover once it
            // lands; it is the user's request, not a leftover automatic start.
            isTransitioning: isTransitioning && !isStartingFromControl
        )
        switch action {
        case .none:
            return
        case .stop:
            Self.logger.info("App returned to the presented player; stopping PiP")
            controller?.stopPictureInPicture()
        case .stopOnceStarted:
            Self.logger.info("App returned to the presented player while PiP was starting")
            shouldStopForForegroundReturn = true
        }
    }

    // MARK: - Aether source binding

    private func receiveNativePlayer(_ player: AVPlayer?) {
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        currentPlayer = player

        guard let player else {
            if sourceKind == .native {
                if isEngaged {
                    pendingRebind = true
                } else {
                    releaseController(stopIfActive: false)
                }
            }
            refreshExternalPlaybackState()
            return
        }

        externalPlaybackObservation = player.observe(
            \.isExternalPlaybackActive,
            options: [.initial, .new]
        ) { [weak self, weak player] _, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, self.currentPlayer === player else { return }
                self.refreshExternalPlaybackState()
            }
        }

        if let layer = engine?.nativePlayerLayer {
            bindNativeLayer(layer)
        }
        refreshExternalPlaybackState()
    }

    private func receiveSoftwareSource(_ source: SoftwarePiPSource?) {
        guard let source else {
            if sourceKind == .software {
                if isEngaged {
                    pendingRebind = true
                } else {
                    releaseController(stopIfActive: false)
                }
            }
            return
        }
        bindSoftwareSource(source)
        refreshExternalPlaybackState()
    }

    private func adoptCurrentEngineSource() {
        guard let engine else { return }
        if engine.currentAVPlayer != nil, let layer = engine.nativePlayerLayer {
            bindNativeLayer(layer)
        } else if let source = engine.softwarePiPSource {
            bindSoftwareSource(source)
        } else if !isEngaged {
            releaseController(stopIfActive: false)
        }
    }

    private func bindNativeLayer(_ layer: AVPlayerLayer) {
        guard isSupported else {
            hasSource = false
            return
        }

        if sourceKind == .native, attachedLayer === layer {
            hasSource = true
            pendingRebind = false
            shouldStopForSourceChange = false
            return
        }

        if isEngaged {
            pendingRebind = true
            shouldStopForSourceChange = true
            Self.logger.info("Native PiP source changed while active; stopping for a safe rebind")
            controller?.stopPictureInPicture()
            return
        }

        releaseController(stopIfActive: false)
        guard let pictureInPicture = AVPictureInPictureController(playerLayer: layer) else {
            Self.logger.error("AVPictureInPictureController rejected Aether's native player layer")
            return
        }
        let proxy = DelegateProxy(coordinator: self)
        configureController(pictureInPicture, proxy: proxy)
        sourceKind = .native
        attachedLayer = layer
        softwareSource = nil
        hasSource = true
        pendingRebind = false
        shouldStopForSourceChange = false
        Self.logger.info("PiP bound to Aether native player layer")
    }

    private func bindSoftwareSource(_ source: SoftwarePiPSource) {
        guard isSupported else {
            hasSource = false
            return
        }

        if sourceKind == .software, let controller, let proxy = delegateProxy {
            if softwareSource === source {
                hasSource = true
                pendingRebind = false
                shouldStopForSourceChange = false
                return
            }
            if isEngaged {
                // A software reload creates a new display layer. Replacing the
                // ContentSource on the same controller keeps the PiP window up.
                softwareSource = source
                controller.contentSource = AVPictureInPictureController.ContentSource(
                    sampleBufferDisplayLayer: source.layer,
                    playbackDelegate: proxy
                )
                // Aether clears this when it stops a software stream. Without
                // it, the next one loses its picture in the background.
                engine?.pictureInPictureActive = true
                hasSource = true
                pendingRebind = false
                shouldStopForSourceChange = false
                Self.logger.info("PiP swapped to Aether's reloaded software source")
                return
            }
        }

        if isEngaged {
            pendingRebind = true
            shouldStopForSourceChange = true
            Self.logger.info("PiP backend class changed while active; stopping for a safe rebind")
            controller?.stopPictureInPicture()
            return
        }

        releaseController(stopIfActive: false)
        let proxy = DelegateProxy(coordinator: self)
        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: source.layer,
            playbackDelegate: proxy
        )
        let pictureInPicture = AVPictureInPictureController(contentSource: contentSource)
        configureController(pictureInPicture, proxy: proxy)
        sourceKind = .software
        softwareSource = source
        attachedLayer = nil
        hasSource = true
        pendingRebind = false
        shouldStopForSourceChange = false
        Self.logger.info("PiP bound to Aether software sample-buffer source")
    }

    private func configureController(
        _ pictureInPicture: AVPictureInPictureController,
        proxy: DelegateProxy
    ) {
        controllerGeneration &+= 1
        let generation = controllerGeneration
        controller = pictureInPicture
        delegateProxy = proxy
        pictureInPicture.delegate = proxy
        pictureInPicture.canStartPictureInPictureAutomaticallyFromInline = true
        pictureInPicture.requiresLinearPlayback = playsLinearly
        possibleObservation = pictureInPicture.observe(
            \.isPictureInPicturePossible,
            options: [.initial, .new]
        ) { [weak self] observed, _ in
            let isPossible = observed.isPictureInPicturePossible
            Task { @MainActor [weak self] in
                guard let self, self.controllerGeneration == generation else { return }
                self.isPossible = isPossible
            }
        }
    }

    private func releaseController(stopIfActive: Bool) {
        controllerGeneration &+= 1
        if stopIfActive, let controller,
           controller.isPictureInPictureActive || isEngaged {
            controller.stopPictureInPicture()
        }
        releasePlaceholder()
        controller?.delegate = nil
        possibleObservation?.invalidate()
        possibleObservation = nil
        controller = nil
        delegateProxy = nil
        attachedLayer = nil
        softwareSource = nil
        sourceKind = nil
        hasSource = false
        isPossible = false
        isActive = false
        isTransitioning = false
        isStartingFromControl = false
        isRestoringUserInterface = false
        shouldStopForForegroundReturn = false
    }

    /// Release the bound graph.
    ///
    /// `releaseController(stopIfActive:)` detaches the AVKit delegate in the same
    /// turn it asks for a stop, so `handleDidStop` can never arrive for a
    /// controller torn down here. When PiP was engaged, that callback was the
    /// only thing that would have ended the engagement, and the engaged owner has
    /// already deferred its own `cleanup()` — final progress and the server
    /// session stop — waiting for exactly that. So run the engagement-ended work
    /// synchronously instead of dropping it on the floor.
    ///
    /// `continuingOwner` is the owner about to take the coordinator over. It only
    /// matters when the same owner rebinds a replacement engine: that session is
    /// not ending, so its cleanup must not run.
    private func tearDownBoundSession(continuingOwner: AnyObject?) {
        engine?.pictureInPictureActive = false
        engine?.setNativeSubtitleRendering(false)
        subscriptions.removeAll()
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
        routeChangeObserver = nil
        releaseController(stopIfActive: true)
        currentPlayer = nil
        isExternalPlaybackActive = false
        pendingRebind = false
        shouldStopForSourceChange = false
        engine = nil
        lifecycleOwner = nil

        // Hand the engagement off before the references go, and keep the owner
        // alive across its own cleanup — `engagedOwner` is the only strong
        // reference holding it up.
        let isEndingEngagement = engagedOwner != nil && engagedOwner !== continuingOwner
        let endedOwner = engagedOwner
        let endedEngagementHandler = isEndingEngagement ? onEngagementEnded : nil
        // Cleared first so a late `handleDidStop`, or the owner-keyed
        // `endSession` that its `cleanup()` calls back into, both find nothing
        // left to end and cannot run this a second time.
        engagedOwner = nil
        onEngagementEnded = nil
        onRestoreUserInterface = nil
        onStartFailure = nil

        if let endedEngagementHandler {
            Self.logger.info("PiP torn down while engaged; running the outgoing session's cleanup")
            withExtendedLifetime(endedOwner) { endedEngagementHandler() }
        }
    }

    // MARK: - External playback + subtitle ownership

    private func refreshExternalPlaybackState() {
        let hasNativePicture = currentPlayer != nil
            || sourceKind == .native
            || engine?.nativePlayerLayer != nil
        let routeIsExternal = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .airPlay || $0.portType == .HDMI
        }
        let active = currentPlayer?.isExternalPlaybackActive == true
            || (hasNativePicture && routeIsExternal)
        isExternalPlaybackActive = active
        syncNativeSubtitleRendering()
    }

    private func syncNativeSubtitleRendering() {
        guard let engine else { return }
        // This handoff applies only to Aether's loopback-native route. Remote
        // HLS subtitles already live in AVPlayer's media-selection group (and
        // use ids absent from the generated rendition table); software PiP
        // burns its overlay into the sample-buffer frames itself.
        guard engine.videoRoute == .loopback else { return }
        engine.setNativeSubtitleRendering(
            engine.pictureInPictureActive || isExternalPlaybackActive
        )
    }

    // MARK: - AVKit delegate callbacks

    func handleWillStart() {
        // This callback is synchronous on the main thread. Set Aether first so
        // its did-enter-background observer sees PiP as a keepalive reason.
        engine?.pictureInPictureActive = true
        engagedOwner = lifecycleOwner
        isTransitioning = true
        isRestoringUserInterface = false
        syncNativeSubtitleRendering()
        hidePlaceholderOnceShown()
    }

    /// The layer that shows the video in the app.
    private var sourceLayer: CALayer? { attachedLayer ?? softwareSource?.layer }
    /// AVKit's icon over it. A reloaded stream has a new layer and icon.
    private var placeholder: CALayer? {
        sourceLayer?.sublayers?.first { "\(type(of: $0))".contains("PictureInPicture") }
    }

    /// AVKit covers the video layer with its Picture in Picture icon once the
    /// window has lifted off, and gives no callback for it. Hide it while the
    /// full-screen player is in view, and let a live channel's player close
    /// then: AVKit reports the start only when the window has come to rest.
    /// Without a match the icon shows and the player closes at that report.
    private func hidePlaceholderOnceShown() {
        placeholderWatch?.cancel()
        placeholderWatch = Task { [weak self] in
            while !Task.isCancelled, let self, self.isTransitioning {
                if self.placeholder != nil {
                    self.showPlaceholder(false)
                    self.windowDidLiftOff()
                    return
                }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    func windowDidLiftOff() {
        guard isStartingFromControl, playsOnWithoutPlayer, !shouldStopForSourceChange else { return }
        isLeavingPlayer = true
        controlStartToken &+= 1
    }

    /// The channel's player has closed for a window that does not stay.
    private func bringBackPlayer() {
        onRestoreUserInterface?({ _ in })
    }

    /// A channel goes on in the small player when its window does not come. A
    /// film ends without its player, so that stays until the window is there.
    private var playsOnWithoutPlayer: Bool {
        (lifecycleOwner as? PlayerViewModel)?.isLiveChannelPlayback ?? true
    }

    private func showPlaceholder(_ shown: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placeholder?.isHidden = !shown
        CATransaction.commit()
    }

    private func releasePlaceholder() {
        placeholderWatch?.cancel()
        placeholderWatch = nil
        showPlaceholder(true)
        isLeavingPlayer = false
    }

    func handleDidStart() {
        engine?.pictureInPictureActive = true
        isTransitioning = false
        isActive = true
        syncNativeSubtitleRendering()
        Self.logger.info("PiP started")
        let startedFromControl = isStartingFromControl
        isStartingFromControl = false
        let hasLeftPlayer = isLeavingPlayer
        isLeavingPlayer = false
        // The small player shows the icon, and so does a full one opened anew.
        if hasLeftPlayer { showPlaceholder(true) }
        let stopsForForegroundReturn = shouldStopForForegroundReturn
        shouldStopForForegroundReturn = false
        if shouldStopForSourceChange || stopsForForegroundReturn {
            if hasLeftPlayer { bringBackPlayer() }
            controller?.stopPictureInPicture()
        } else if startedFromControl, !hasLeftPlayer {
            controlStartToken &+= 1
        }
    }

    /// AVKit is stopping PiP because the user asked for the full-screen player
    /// back. `completion(true)` must mean the player really is on screen again:
    /// `handleDidStop` reads the outcome to decide whether the engagement — and
    /// with it the deferred `cleanup()` — has to end.
    fileprivate func handleRestoreRequested(completion: @escaping (Bool) -> Void) {
        isRestoringUserInterface = false
        showPlaceholder(false)
        guard let onRestoreUserInterface else {
            // Without an owner nothing can come back, so report failure.
            Self.logger.error("PiP restore requested with no presentation owner")
            completion(false)
            return
        }
        var hasAnswered = false
        onRestoreUserInterface { [weak self] didRestore in
            // AVKit's handler must run exactly once.
            guard !hasAnswered else { return }
            hasAnswered = true
            if didRestore {
                self?.isRestoringUserInterface = true
            } else {
                Self.logger.error("PiP restore could not re-present the player")
            }
            completion(didRestore)
        }
    }

    func handleDidStop() {
        // AVKit fades from its icon to the video, over the picture that the
        // window has just landed on.
        sourceLayer?.removeAnimation(forKey: kCATransition)
        // Stopped before it had started.
        if isLeavingPlayer { bringBackPlayer() }
        isStartingFromControl = false
        releasePlaceholder()
        engine?.pictureInPictureActive = false
        isTransitioning = false
        isActive = false
        syncNativeSubtitleRendering()
        // True only when the app layer confirmed the full-screen player is back
        // on screen. A close-button stop, a failed restore, and a rebind stop
        // all land here as false, and each one has to end the engagement so the
        // deferred `cleanup()` runs.
        let didRestoreUserInterface = isRestoringUserInterface
        isRestoringUserInterface = false
        Self.logger.info(
            "PiP stopped restored=\(didRestoreUserInterface ? 1 : 0, privacy: .public)"
        )

        if pendingRebind {
            pendingRebind = false
            shouldStopForSourceChange = false
            adoptCurrentEngineSource()
        }
        // Released before the callback so the owner-keyed `endSession` that its
        // `cleanup()` may call back into cannot end the same engagement twice.
        let endedOwner = engagedOwner
        engagedOwner = nil
        if !didRestoreUserInterface {
            withExtendedLifetime(endedOwner) { onEngagementEnded?() }
        }
    }

    fileprivate func handleFailedToStart(_ error: Error) {
        if isLeavingPlayer { bringBackPlayer() }
        releasePlaceholder()
        isStartingFromControl = false
        shouldStopForForegroundReturn = false
        engine?.pictureInPictureActive = false
        isTransitioning = false
        isActive = false
        syncNativeSubtitleRendering()
        Self.logger.error(
            "PiP failed to start: \(MediaLogRedactor.sanitize(error), privacy: .public)"
        )
        onStartFailure?(.failed(error))
        if pendingRebind {
            pendingRebind = false
            shouldStopForSourceChange = false
            adoptCurrentEngineSource()
        }
        let endedOwner = engagedOwner
        engagedOwner = nil
        withExtendedLifetime(endedOwner) { onEngagementEnded?() }
    }

    fileprivate func softwareSetPlaying(_ playing: Bool) {
        softwareSource?.setPlaying(playing)
    }

    fileprivate func softwareTimeRange() -> CMTimeRange {
        softwareSource?.timeRange()
            ?? CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    fileprivate func softwareIsPaused() -> Bool {
        softwareSource?.isPaused ?? true
    }

    fileprivate func softwareSkip(by seconds: Double) {
        // The window can still show its buttons for a moment.
        guard lifecycleOwner.map(Self.playsLinearly) != true else { return }
        softwareSource?.skip(by: seconds)
    }

    /// AVKit delivers both delegate protocols on the main thread. The proxy
    /// keeps the observable coordinator independent of NSObject while the
    /// synchronous `assumeIsolated` call preserves will-start ordering.
    private final class DelegateProxy: NSObject,
        AVPictureInPictureControllerDelegate,
        AVPictureInPictureSampleBufferPlaybackDelegate
    {
        private weak var coordinator: PictureInPictureCoordinator?

        init(coordinator: PictureInPictureCoordinator) {
            self.coordinator = coordinator
        }

        func pictureInPictureControllerWillStartPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            MainActor.assumeIsolated { coordinator?.handleWillStart() }
        }

        func pictureInPictureControllerDidStartPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            MainActor.assumeIsolated { coordinator?.handleDidStart() }
        }

        func pictureInPictureControllerDidStopPictureInPicture(
            _ pictureInPictureController: AVPictureInPictureController
        ) {
            MainActor.assumeIsolated { coordinator?.handleDidStop() }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            failedToStartPictureInPictureWithError error: Error
        ) {
            MainActor.assumeIsolated { coordinator?.handleFailedToStart(error) }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
                @escaping (Bool) -> Void
        ) {
            MainActor.assumeIsolated {
                guard let coordinator else {
                    completionHandler(false)
                    return
                }
                coordinator.handleRestoreRequested(completion: completionHandler)
            }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            setPlaying playing: Bool
        ) {
            MainActor.assumeIsolated { coordinator?.softwareSetPlaying(playing) }
        }

        func pictureInPictureControllerTimeRangeForPlayback(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> CMTimeRange {
            MainActor.assumeIsolated {
                coordinator?.softwareTimeRange()
                    ?? CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
            }
        }

        func pictureInPictureControllerIsPlaybackPaused(
            _ pictureInPictureController: AVPictureInPictureController
        ) -> Bool {
            MainActor.assumeIsolated { coordinator?.softwareIsPaused() ?? true }
        }

        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            didTransitionToRenderSize newRenderSize: CMVideoDimensions
        ) {}

        /// Picture in Picture cannot follow the profile's skip intervals.
        /// AVKit draws the skip glyphs and chooses `skipInterval`, and it has
        /// no public API to set either. The native `AVPlayerLayer` route
        /// seeks inside AVKit without calling this at all. Honor the system
        /// interval so the jump matches the glyph the user pressed.
        func pictureInPictureController(
            _ pictureInPictureController: AVPictureInPictureController,
            skipByInterval skipInterval: CMTime,
            completion completionHandler: @escaping () -> Void
        ) {
            MainActor.assumeIsolated {
                coordinator?.softwareSkip(by: skipInterval.seconds)
            }
            completionHandler()
        }
    }
}
#endif
