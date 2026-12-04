import AetherEngine
import SwiftUI

/// Full-screen video player. Thin shell around `PlayerViewModel` that picks
/// the platform-appropriate controls overlay. iOS gets touch-driven controls
/// with bottom sheets; tvOS gets a focus-driven transport bar plus the
/// floating HUD for route, track, chapter, and playback controls.
struct PlayerView: View {
    let contentId: String
    let libraryId: Int?
    let preferredFileId: Int?
    /// The viewer picked `preferredFileId` in a version picker.
    let pinsVersion: Bool
    let preferredAudioTrackIndex: Int?
    let preferredSubtitleTrackIndex: Int?
    /// `true` when the caller explicitly asked to restart from zero rather
    /// than honoring the server-side resume position. Forwarded to the
    /// session bridge so both direct-play and transcode paths align.
    let startFromBeginning: Bool
    let resumePositionOverride: Double?
    let prefersLastUsedVersion: Bool
    /// Set when the caller wants offline playback of a completed download.
    /// Routes the prepare through `OfflinePlaybackBuilder` (stored manifest
    /// + local media file, no server session) so playback works with no
    /// network and progress queues for the next `/sync/progress` flush.
    let offlineDownloadId: String?
    /// Optional poster/backdrop URLs the presenter already has on hand.
    /// When set, the now-playing widget skips its own catalog-item fetch
    /// for artwork. Nil falls back to the prior fetch-on-prepare path.
    let posterURLHint: String?
    let backdropURLHint: String?
    let watchPartyContext: WatchPartyPlaybackContext?
    let shuffle: APIv2Shuffle?
    let onPlaybackStarted: (() -> Void)?
    let onDismissRequested: (() -> Void)?

    @StateObject private var viewModelBox: PlayerViewModelBox
    private var viewModel: PlayerViewModel {
        get { viewModelBox.model }
        nonmutating set { viewModelBox.model = newValue }
    }
    @State private var didNotifyPlaybackStarted = false
    @State private var showsPartyPanel = false
    /// The loading spinner is up, on its show delay and minimum time.
    @State private var showsLoadingSpinner = false
    @Environment(\.dismiss) var dismiss
    #if os(iOS)
    @State private var orientationCoordinator = PlayerOrientationCoordinator.shared
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    /// Set while an iPhone Duo is half-folded with its fold across the screen.
    @State private var tabletopLayout: PlayerTabletopLayout?
    @Environment(\.scenePhase) private var scenePhase
    #endif
    #if os(tvOS)
    /// The buffering prompt's buttons mirror in RTL; remote presses don't.
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var remoteIdentityNotice: RemotePlaybackIdentityManager.ActiveIdentity?
    @State private var isTimelinePreviewVisible = false
    @State private var timelineSelectionRequest: UUID?
    @State private var timelinePreviewHideTask: Task<Void, Never>?
    /// A finger rests on the clickpad. The passive timeline stays up until
    /// it lifts.
    @State private var isTouchSurfaceContactActive = false
    /// The buffering pill's buttons. Owned here because the pill is drawn at
    /// the notice position; `TVPlayerControls` applies its focus rules.
    @FocusState private var focusedBufferingAction: TVBufferingQualityPill.Action?
    /// The prompt's button that a press capture's Select answers while the
    /// controls are hidden. Left and Right move it between Lower quality and
    /// Keep quality; each new pill starts on its primary action.
    @State private var bufferingSelectTarget: TVBufferingQualityPill.Action = .primary
    /// `TVPlayerControls`' explicit timeline scrub, which takes the buffering
    /// pill out of the focus graph.
    @State private var isTimelineScrubbing = false
    /// The player menu's last-used tab. Kept here, not in `TVPlayerControls`,
    /// because a hold seek unmounts the controls and would reset it.
    @State private var activeHUDTab: TVPlayerInfoHUD.Tab = .info
    #endif

    init(
        contentId: String,
        libraryId: Int? = nil,
        preferredFileId: Int? = nil,
        pinsVersion: Bool = false,
        preferredAudioTrackIndex: Int? = nil,
        preferredSubtitleTrackIndex: Int? = nil,
        startFromBeginning: Bool = false,
        resumePositionOverride: Double? = nil,
        prefersLastUsedVersion: Bool = false,
        offlineDownloadId: String? = nil,
        posterURLHint: String? = nil,
        backdropURLHint: String? = nil,
        watchPartyContext: WatchPartyPlaybackContext? = nil,
        shuffle: APIv2Shuffle? = nil,
        onPlaybackStarted: (() -> Void)? = nil,
        onDismissRequested: (() -> Void)? = nil
    ) {
        self.contentId = contentId
        self.libraryId = libraryId
        _viewModelBox = StateObject(wrappedValue: PlayerViewModelBox(PlayerViewModel(libraryId: libraryId)))
        self.preferredFileId = preferredFileId
        self.pinsVersion = pinsVersion
        self.preferredAudioTrackIndex = preferredAudioTrackIndex
        self.preferredSubtitleTrackIndex = preferredSubtitleTrackIndex
        self.startFromBeginning = startFromBeginning
        self.resumePositionOverride = resumePositionOverride
        self.prefersLastUsedVersion = prefersLastUsedVersion
        self.offlineDownloadId = offlineDownloadId
        self.posterURLHint = posterURLHint
        self.backdropURLHint = backdropURLHint
        self.watchPartyContext = watchPartyContext
        self.shuffle = shuffle
        self.onPlaybackStarted = onPlaybackStarted
        self.onDismissRequested = onDismissRequested
    }

    var body: some View {
        PlayerSurfaceLayout(
            isPreview: viewModel.showNextUpScreen,
            fitsSafeArea: viewModel.settings.videoGravity == .fit
        ) {
            playerSurface()
                .opacity(viewModel.error == nil ? 1 : 0)
                .accessibilityHidden(viewModel.error != nil)
        } content: {
            ZStack {
                Color.black.ignoresSafeArea()
                    #if os(iOS)
                    .onTapGesture {
                        // Loaded playback uses MobilePlayerGestureLayer.
                        // Keep tap-to-reveal available before it mounts too.
                        if viewModel.isStartingPlayback || viewModel.error != nil {
                            viewModel.toggleControls()
                        }
                    }
                    #endif
                if viewModel.showNextUpScreen && viewModel.error == nil {
                    PlayerNextUpScreen(
                        viewModel: viewModel,
                        // Close always leaves the player. Keep Watching is its own
                        // pill wherever the screen offers it (`nextUpOffersKeepWatching`).
                        // The tvOS Menu button still keeps watching (onExitCommand).
                        onClose: { dismissPlayer() },
                        onStopShuffling: {
                            viewModel.stopShuffling()
                            dismissPlayer()
                        }
                    )
                }
            }
        }
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                if let error = viewModel.error {
                    errorView(error)
                        #if os(iOS)
                        // Centred in the player rather than pinned to the top
                        // edge, where it ran under the status bar in portrait
                        // and against the screen edge in landscape.
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        #endif
                    #if os(iOS)
                    loadingCloseButton
                    #endif
                } else {
                    if !viewModel.showNextUpScreen {

                        #if os(tvOS)
                        // Focus sink with UIKit-backed press capture. Mounted
                        // whenever the transport overlay is hidden OR a seek
                        // session is active — in both cases it's the sole target
                        // for the Siri Remote.
                        //
                        // Two modes:
                        //   • Not in seek mode: Tap Left/Right = quick skip,
                        //     shown on the passive timeline with a preview
                        //     card, Tap Down = open the player menu, Tap Up = reveal the
                        //     full transport HUD, Tap Select = pause and
                        //     enter the focused timeline,
                        //     Hold Left/Right = enter seek mode.
                        //   • In seek mode: Tap Left/Right = adjust rate along
                        //     the signed ladder, Tap Select = commit + exit,
                        //     Menu = cancel + exit (handled in onExitCommand).
                        //     Taps against Up/Down are ignored; holds are no-ops.
                        // While a buffering, intro-skip or recap/credits pill
                        // is up the sink stays mounted and Select acts on the
                        // pill (the spec's root-level Select), so every other
                        // press keeps its playback meaning and a timed pill's
                        // timer runs on regardless.
                        // The buffering prompt is the exception: it has two
                        // buttons, so Left and Right move between them instead
                        // of skipping.
                        // Never while the HUD is presented: the sink and the HUD's
                        // focus graph would be two owners for the same presses
                        // (docs/tvos-focus.md), and the sink's Down handler
                        // force-switches the HUD tab underneath the user.
                        if !viewModel.isStartingPlayback && !viewModel.isHUDPresented &&
                            (!viewModel.showControls || viewModel.isHoldSeeking) {
                            TVPressCaptureView(
                                onArrowTap: { direction in
                                    if viewModel.isHoldSeeking {
                                        switch direction {
                                        case .left:  viewModel.adjustHoldSeekRate(delta: -1)
                                        case .right: viewModel.adjustHoldSeekRate(delta: +1)
                                        case .up, .down: break
                                        }
                                    } else if !moveBufferingSelectTarget(direction) {
                                        switch direction {
                                        case .left, .right:
                                            if viewModel.quickSkip(forward: direction == .right) {
                                                showQuickSkipTimeline()
                                            }
                                        case .down:  viewModel.openInfoHUD()
                                        case .up:    viewModel.revealControls()
                                        }
                                    }
                                },
                                onArrowHoldBegin: { direction in
                                    // Only Left / Right enter seek mode. Hold on
                                    // Up / Down is ignored so it can't be
                                    // accidentally triggered while skipping.
                                    switch direction {
                                    case .left:  viewModel.beginHoldSeek(forward: false)
                                    case .right: viewModel.beginHoldSeek(forward: true)
                                    case .up, .down: break
                                    }
                                },
                                onTouchSurfaceContactBegan: {
                                    isTouchSurfaceContactActive = true
                                    handleTimelinePreviewContactBegan()
                                },
                                onTouchSurfaceContactEnded: {
                                    isTouchSurfaceContactActive = false
                                    scheduleTimelinePreviewHide()
                                },
                                onTouchSurfaceContactCancelled: {
                                    isTouchSurfaceContactActive = false
                                    scheduleTimelinePreviewHide()
                                },
                                onSelect: {
                                    if viewModel.isHoldSeeking {
                                        viewModel.commitHoldSeek()
                                    } else if viewModel.showBufferingPill {
                                        // Never up together with the intro
                                        // pill: the controller holds one back.
                                        selectBufferingTarget()
                                    } else if viewModel.showIntroSkip {
                                        viewModel.selectIntroSkipPrompt()
                                    } else if viewModel.showSegmentSkip {
                                        // After the intro pill, which the
                                        // recap/credits pill waits for.
                                        viewModel.skipCurrentSegment()
                                    } else if viewModel.isPlaying {
                                        hideTimelinePreview(immediately: true)
                                        viewModel.pauseForTimelineSelection()
                                        timelineSelectionRequest = UUID()
                                    } else {
                                        viewModel.revealControls()
                                    }
                                }
                            )
                            .ignoresSafeArea()
                        }

                        // A buffering pill can show while a load is starting and
                        // nothing above is mounted. Give it a sink of its own
                        // that answers Select, moves between the prompt's
                        // buttons on Left and Right, and leaves every other
                        // press inert, as during any start; Menu reaches
                        // `onExitCommand` through it.
                        if capturesSelectForBufferingPillWhileLoading {
                            TVPressCaptureView(
                                onArrowTap: { _ = moveBufferingSelectTarget($0) },
                                onSelect: { selectBufferingTarget() }
                            )
                            .ignoresSafeArea()
                        }

                        // Mounted through every stall once the load has shown a
                        // frame (rebuffers, seeks, and Protocol V3 replans for
                        // track or quality changes made from inside the HUD), so
                        // the transport and the HUD's @State/@FocusState survive
                        // them. A replacement load closes the HUD in
                        // `resetPublishedLoadState`, so cold starts and item
                        // changes unmount until their first frame.
                        if (!viewModel.isStartingPlayback || viewModel.isHUDPresented) && !viewModel.isHoldSeeking {
                            TVPlayerControls(
                                viewModel: viewModel,
                                showsTimelinePreview: isTimelinePreviewVisible,
                                timelineSelectionRequest: timelineSelectionRequest,
                                bufferingPillFocus: $focusedBufferingAction,
                                showsCornerCapsule: showsWatchPartySyncCapsule,
                                activeHUDTab: $activeHUDTab,
                                onTimelineScrubbingChange: { isTimelineScrubbing = $0 },
                                onDismiss: { dismissPlayer() }
                            )
                        }

                        // Speed-indicator chip shown only while a seek session is
                        // active. The overlay/scrubber is suppressed during the
                        // session (so the capture view keeps focus), so this chip
                        // is the sole source of visual feedback until Select
                        // commits or Menu cancels.
                        if viewModel.isHoldSeeking {
                            HoldSeekIndicator(
                                rate: viewModel.holdSeekRate,
                                previewTime: viewModel.scrubPreviewTime,
                                duration: viewModel.duration,
                                previewImage: viewModel.scrubPreviewImage
                            )
                            .transition(.opacity)
                            .allowsHitTesting(false)
                        }
                        #else
                        // The full controls overlay (and its close button) only
                        // mounts once the load shows its first frame, so a
                        // standalone close control must remain available through
                        // a tap while it starts. A later stall keeps the
                        // controls. tvOS gets this via Menu in `onExitCommand`.
                        if viewModel.isStartingPlayback {
                            loadingCloseButton
                        } else {
                            // Invisible gestures (tap-to-toggle, double-tap skip,
                            // hold-2×, edge swipes, pinch) live in a dedicated
                            // layer under the button overlay.
                            MobilePlayerGestureLayer(viewModel: viewModel)
                                // Double-tap left skips back, as the timeline
                                // runs left to right in every language.
                                .mediaLayoutDirection()
                                // Above the controls while they show, so the
                                // volume buttons' chip isn't dimmed by the
                                // scrim. The layer takes no touches then.
                                .zIndex(viewModel.showControls ? 1 : 0)
                            MobilePlayerControls(
                                viewModel: viewModel,
                                showsLoadingSpinner: showsLoadingSpinner,
                                onDismiss: { dismissPlayer() }
                            )
                        }
                        #endif

                        subtitleSyncIndicator
                    }

                    // Outside the playback-only branch, so an end that stopped
                    // short explains itself on the end-of-playback screen too,
                    // above that screen's video preview. The buffering pill
                    // shares the notice stack, in its top-trailing corner and
                    // below any notice.
                    #if os(tvOS)
                    // Below the player menu's panel while it is open, so the
                    // pill never covers its tabs.
                    PlayerNoticeStack(pillMinY: viewModel.isHUDPresented ? Self.playerMenuPanelBottom : SiloTheme.safePadding) {
                        if let identity = remoteIdentityNotice {
                            RemotePlaybackIdentityNotice(identity: identity)
                                .transition(.opacity)
                        } else if let notice = viewModel.presentedNotice {
                            PlayerNoticeOverlay(notice: notice)
                        } else if viewModel.playbackMenuHint.isVisible {
                            // Gives way to any notice, which ends it.
                            PlaybackMenuHintView()
                        }
                        tvBufferingPill
                    }
                    // Slides in, and out when its timer runs out; an answer
                    // takes it down at once (see `selectBufferingPrimary`).
                    .animation(.easeOut(duration: 0.2), value: viewModel.showBufferingPill)
                    .animation(.easeOut(duration: SiloTheme.fastDuration), value: viewModel.isHUDPresented)
                    .animation(.easeInOut(duration: 0.3), value: viewModel.playbackMenuHint.isVisible)
                    #else
                    // Below the top bar while it shows (two rows in portrait,
                    // one in landscape), so the pill never covers its buttons.
                    GeometryReader { proxy in
                        let portrait = proxy.size.width < proxy.size.height
                        PlayerNoticeStack(
                            pillMinY: viewModel.shouldShowMobilePlayerChrome
                                ? Self.topBarBottom(portrait: portrait)
                                : SiloTheme.safePadding
                        ) {
                            if let notice = viewModel.presentedNotice {
                                PlayerNoticeOverlay(notice: notice)
                            }
                            mobileBufferingPill
                        }
                        // Slides in, and out when its timer runs out; a tap
                        // takes it down at once (see `selectBufferingPrimary`).
                        .animation(.easeOut(duration: 0.2), value: viewModel.showBufferingPill)
                        .animation(.easeOut(duration: 0.2), value: viewModel.shouldShowMobilePlayerChrome)
                    }
                    #endif
                    #if os(iOS)
                    // Above the notice, which starts at the same corner.
                    if viewModel.showNextUpScreen { loadingCloseButton }
                    #endif

                    loadingSpinner

                    // A party wait names its reason in the corner. The buffering
                    // pill, which already says playback is buffering, takes its
                    // place while it shows.
                    #if os(tvOS)
                    if showsWatchPartySyncCapsule, let message = watchPartySyncMessage {
                        PlayerBufferingCapsule(message: message)
                    }
                    #endif
                }
            }
        }
        .playerLoadingSpinnerVisibility(isActive: isLoadingSpinnerActive, isVisible: $showsLoadingSpinner)
        #if os(iOS)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
            orientationCoordinator.refreshInterfaceOrientation()
        }
        // Tabletop posture: video above the fold, controls below. Next Up
        // keeps its own layout.
        .onPlayerTabletopLayoutChange { layout in
            tabletopLayout = layout
        }
        .environment(\.playerTabletopLayout, viewModel.showNextUpScreen ? nil : tabletopLayout)
        .animation(.easeInOut(duration: 0.25), value: tabletopLayout)
        // Hardware keyboards (iPad, or the iOS app running on a Mac) get no
        // key events from the touch gesture layer. Space toggles playback,
        // matching the macOS player.
        .background {
            Button(.playerControlsPlayPause) { viewModel.togglePlayPause() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
                .accessibilityHidden(true)
                .disabled(
                    viewModel.isStartingPlayback || viewModel.error != nil || viewModel.showNextUpScreen
                        || showsPartyPanel || !viewModel.canRequestPlayPause
                )
        }
        .gesture(
            PlayerTrackpadScrubRecognizer(
                viewModel: viewModel,
                isEnabled: !viewModel.isStartingPlayback && viewModel.error == nil
                    && !viewModel.showNextUpScreen
            )
        )
        #endif
        #if os(tvOS)
        // Physical Play/Pause on the Siri remote always toggles playback
        // and brings the transport bar back.
        .onPlayPauseCommand {
            if viewModel.showNextUpScreen {
                viewModel.playNextEpisodeNow()
            } else {
                viewModel.togglePlayPause()
            }
        }
        // Menu button: step seek-session → HUD → buffering pill → (starting:
        // dismiss) → timed skip pill → overlay → dismiss.
        // Matches the Infuse / Apple TV pattern. Runs at the shell level
        // so it fires even if focus has drifted — the HUD's own
        // `onExitCommand` handles the common case where focus is inside
        // it; this fallback keeps the user from getting stuck.
        .onExitCommand {
            if viewModel.showNextUpScreen {
                if !viewModel.keepWatchingCurrentEpisode() {
                    dismissPlayer()
                }
            } else if viewModel.isHoldSeeking {
                viewModel.cancelHoldSeek()
            } else if viewModel.isHUDPresented {
                // Before the starting escape: Menu with the HUD open closes
                // the HUD, not the player. A start that never shows a frame
                // is still escapable — the first Menu closes the HUD, the
                // next one lands below.
                viewModel.closeHUD()
            } else if viewModel.dismissBufferingPill() {
                // Before the starting escape too: the pill can show while a
                // load starts, and Menu answers it instead of exiting. The
                // press ends there; the next Menu behaves normally.
            } else if viewModel.isStartingPlayback {
                dismissPlayer()
            } else if viewModel.dismissIntroSkipPrompt() || viewModel.dismissSegmentSkipPrompt() {
                // A timed skip pill is the most transient thing on screen:
                // Menu takes it down and the press ends there, so it can
                // neither hide the controls nor exit. The next Menu behaves
                // normally, and so does Menu over the untimed pill. Below the
                // starting escape because the controls, pill included, are not
                // drawn while a load starts.
            } else if !viewModel.isPlaying {
                // While paused, Menu exits the player instead of hiding the
                // controls over a frozen frame.
                dismissPlayer()
            } else if viewModel.showControls {
                viewModel.dismissControls()
            } else {
                dismissPlayer()
            }
        }
        #endif
        .onChange(of: viewModel.isPlaying) { _, isPlaying in
            guard isPlaying, !didNotifyPlaybackStarted else { return }
            didNotifyPlaybackStarted = true
            onPlaybackStarted?()
        }
        #if os(tvOS)
        .onChange(of: viewModel.showControls) { _, visible in
            if visible {
                hideTimelinePreview()
            }
        }
        .onChange(of: playbackMenuHintConditions, initial: true) { _, conditions in
            viewModel.playbackMenuHint.update(conditions)
        }
        // Up Next replaces the controls, so the preview must not carry over
        // to the next episode's first frame.
        .onChange(of: viewModel.showNextUpScreen) { _, shown in
            if shown {
                hideTimelinePreview(immediately: true)
            }
        }
        .onChange(of: viewModel.bufferingPill?.kind) { _, _ in
            bufferingSelectTarget = .primary
        }
        #endif
        #if os(iOS)
        // Like AVKit's stock player, a PiP start from the player's own control
        // returns the user to the app while the video continues in the window.
        // Only the cover closes: `playerPresentationDidDisappear` defers the
        // engaged session's cleanup, and AVKit's restore re-presents it.
        .onChange(of: pictureInPicture.controlStartToken) { _, _ in
            guard pictureInPicture.ownsEngagedSession(viewModel) else { return }
            closePresentation()
        }
        // Hand the user's brightness back while the app is away, and take the
        // player's level again on return unless the user changed it. Automatic
        // PiP on backgrounding keeps this cover, so coming back to the app
        // lands on the player itself; end PiP into it.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                PlayerScreenBrightness.shared.resume()
                pictureInPicture.stopForReturnToPresentedPlayer(owner: viewModel)
            } else {
                PlayerScreenBrightness.shared.suspend()
            }
        }
        #endif
        .onChange(of: viewModel.remoteDismissToken) { _, newValue in
            guard newValue != nil else { return }
            dismissPlayer()
        }
        #if os(tvOS)
        // A tvOS sheet is a narrow centered card; the lobby needs the screen.
        .fullScreenCover(isPresented: $showsPartyPanel) {
            WatchPartyRoomPanel(session: .shared, playbackEnded: viewModel.hasReachedEndOfFile)
        }
        #else
        .sheet(isPresented: $showsPartyPanel) {
            WatchPartyRoomPanel(session: .shared, playbackEnded: viewModel.hasReachedEndOfFile)
        }
        .onChange(of: showsPartyPanel) { _, isPresented in
            orientationCoordinator.setPlayerCovered(isPresented)
        }
        #endif
        .onAppear {
            if let context = watchPartyContext {
                #if os(iOS)
                orientationCoordinator.activatePlayer()
                viewModel.playerPresentationDidAppear()
                #endif
                let adapter = WatchPartyPlaybackAdapter(player: viewModel)
                WatchPartySession.shared.bind(adapter, context: context)
                #if os(tvOS)
                TVControlReceiver.shared.registerPlayer(viewModel, contentId: contentId)
                #endif
                return
            }
            #if os(iOS)
            // A Picture in Picture restore re-presents this cover for a session
            // that is still playing. Adopt that view model instead of minting a
            // new one, and skip the load — the session never stopped.
            if let restored = PlayerPresentationRestoration.consumeAdoption(matching: contentId) {
                viewModel = restored
                orientationCoordinator.activatePlayer()
                restored.playerPresentationDidAppear()
                bindPictureInPicture(to: restored)
                return
            }
            #endif
            let activeViewModel: PlayerViewModel
            if viewModel.needsReplacementForPresentation {
                let replacement = PlayerViewModel(libraryId: libraryId)
                viewModel = replacement
                activeViewModel = replacement
            } else {
                activeViewModel = viewModel
            }
            #if os(iOS)
            orientationCoordinator.activatePlayer()
            activeViewModel.playerPresentationDidAppear()
            bindPictureInPicture(to: activeViewModel)
            #endif
            activeViewModel.applyArtworkURLHints(posterURL: posterURLHint, backdropURL: backdropURLHint)
            activeViewModel.loadAndPlay(
                contentId: contentId,
                preferredFileId: preferredFileId,
                pinsVersion: pinsVersion,
                preferredAudioTrackIndex: preferredAudioTrackIndex,
                preferredSubtitleTrackIndex: preferredSubtitleTrackIndex,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePositionOverride,
                prefersLastUsedVersion: prefersLastUsedVersion,
                offlineDownloadId: offlineDownloadId,
                shuffle: shuffle
            )
            #if os(tvOS)
            TVControlReceiver.shared.registerPlayer(activeViewModel, contentId: contentId)
            withAnimation(.easeInOut(duration: 0.2)) {
                remoteIdentityNotice = RemotePlaybackIdentityManager.shared.activeIdentity
            }
            #endif
        }
        #if os(tvOS)
        .task(id: remoteIdentityNotice?.generationID) {
            guard remoteIdentityNotice != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                remoteIdentityNotice = nil
            }
        }
        #endif
        .onDisappear {
            #if os(tvOS)
            timelinePreviewHideTask?.cancel()
            timelinePreviewHideTask = nil
            #endif
            #if os(iOS)
            viewModel.playerPresentationDidDisappear()
            #else
            viewModel.cleanup()
            #endif
            #if os(tvOS)
            TVControlReceiver.shared.unregisterPlayer(viewModel)
            #endif
            #if os(iOS)
            orientationCoordinator.deactivatePlayer()
            PlayerScreenBrightness.shared.restore()
            #endif
            #if os(tvOS)
            // A detail/Home read launched synchronously from this disappear
            // can beat cleanup's final progress POST and cache the old watched
            // state. Capture the mutation set now, then invalidate and reload
            // only after the session bridge has finished its final write.
            let touchedContentIds = viewModel.contentIdsNeedingDetailRefresh.isEmpty
                ? Set([contentId])
                : viewModel.contentIdsNeedingDetailRefresh
            Task { @MainActor in
                await viewModel.waitForCleanupCompletion()

                // A Home request may have started as the cover disappeared.
                // Retire that generation before asking for the authoritative
                // Continue Watching row produced by the completed write.
                PersonalStateSync.invalidateDerivedLists()

                await ItemDetailCache.shared.refreshAfterPlayback(contentIds: touchedContentIds)
            }
            #endif
        }
        .siloStatusBarHidden()
        #if !os(tvOS)
        .navigationBarHidden(true)
        #endif
        .preferredColorScheme(.dark)
    }

    private func dismissPlayer() {
        if watchPartyContext != nil, WatchPartySession.shared.isEngaged, viewModel.remoteDismissToken == nil {
            showsPartyPanel = true
            return
        }
        viewModel.cleanup()
        closePresentation()
    }

    private func closePresentation() {
        if let onDismissRequested {
            onDismissRequested()
        } else {
            dismiss()
        }
    }

    #if os(iOS)
    /// One binding site so the restore and start-failure hooks can never be
    /// installed on one path and forgotten on the other.
    private func bindPictureInPicture(to model: PlayerViewModel) {
        PictureInPictureCoordinator.shared.bind(
            engine: model.aetherEngine,
            owner: model,
            onEngagementEnded: { [weak model] in
                model?.pictureInPictureEngagementDidEnd()
            },
            onRestoreUserInterface: { [weak model] completion in
                guard let model else {
                    // The engaged player is gone; AVKit must not be told the
                    // interface came back.
                    completion(false)
                    return
                }
                model.restorePictureInPictureUserInterface(completion)
            },
            onStartFailure: { [weak model] failure in
                model?.reportPictureInPictureStartFailure(failure)
            }
        )
    }
    #endif

    #if os(tvOS)
    private func handleTimelinePreviewContactBegan() {
        guard viewModel.isPlaying,
              !viewModel.showControls,
              !viewModel.isHUDPresented,
              !viewModel.isHoldSeeking else { return }

        timelinePreviewHideTask?.cancel()
        timelinePreviewHideTask = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            if !isTimelinePreviewVisible {
                isTimelinePreviewVisible = true
            }
        }
    }

    /// A quick skip with the controls hidden: the passive timeline shows the
    /// landing position, with the preview card, and hides 3 s after the last
    /// tap, or after the finger lifts if it still rests on the clickpad. Not
    /// gated on playing, unlike the finger's own preview: the skip happened
    /// either way. Every later tap reaches the press capture again, so taps
    /// keep summing on this timeline.
    private func showQuickSkipTimeline() {
        timelinePreviewHideTask?.cancel()
        timelinePreviewHideTask = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            if !isTimelinePreviewVisible {
                isTimelinePreviewVisible = true
            }
        }
        if !isTouchSurfaceContactActive {
            scheduleTimelinePreviewHide()
        }
    }

    private func scheduleTimelinePreviewHide() {
        guard isTimelinePreviewVisible else { return }
        timelinePreviewHideTask?.cancel()
        timelinePreviewHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            hideTimelinePreview()
        }
    }

    private func hideTimelinePreview(immediately: Bool = false) {
        timelinePreviewHideTask?.cancel()
        timelinePreviewHideTask = nil
        // The quick skip's card goes with the timeline it sits on.
        viewModel.endQuickSkipPreview()
        guard isTimelinePreviewVisible else { return }
        if immediately {
            isTimelinePreviewVisible = false
        } else {
            withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
                isTimelinePreviewVisible = false
            }
        }
    }
    #endif

    /// Video surface. tvOS uses focus-driven transport; on iOS the touch
    /// gestures (tap-to-toggle, pinch, double-tap skip, …) live in
    /// `MobilePlayerGestureLayer`, mounted above this surface.
    ///
    /// Aether owns native/software route selection behind this one surface.
    private func playerSurface() -> some View {
        AetherPlayerSurface(engine: viewModel.aetherEngine)
            .background(Color.black)
            .overlay {
                PlayerSubtitleLayer(viewModel: viewModel)
            }
    }

    #if os(tvOS)
    /// What the start hint needs to know. A notice in the top-centre slot,
    /// the remote's identity included, ends it or holds it back.
    private var playbackMenuHintConditions: PlaybackMenuHint.Conditions {
        PlaybackMenuHint.Conditions(
            isPlaybackOnScreen: viewModel.hasStartedPlayback && viewModel.error == nil &&
                !viewModel.showNextUpScreen,
            isPlaying: viewModel.isPlaying,
            areControlsUp: viewModel.showControls || viewModel.isHUDPresented,
            isHoldSeeking: viewModel.isHoldSeeking,
            isSlotTaken: remoteIdentityNotice != nil || viewModel.presentedNotice != nil
        )
    }

    /// The sync capsule is drawn in the top-trailing corner; the buffering
    /// pill takes that corner while it shows.
    private var showsWatchPartySyncCapsule: Bool {
        !showsBufferingPill && watchPartySyncMessage != nil
    }

    private var watchPartySyncMessage: LocalizedStringResource? {
        guard let context = watchPartyContext, viewModel.error == nil,
              let room = WatchPartySession.shared.room,
              room.roomId == context.roomId, room.selectionRevision == context.selectionRevision,
              room.phase == .playing else { return nil }
        if WatchPartySession.shared.connection == .reconnecting {
            return .watchPartyPlayerReconnecting
        }
        let playback = viewModel.watchPartyPlaybackSnapshot
        if room.playbackState == .waiting || playback.isBuffering || playback.isSeeking
            || room.members.contains(where: { $0.isSelf && $0.isSyncing }) {
            return .watchPartyPlayerSyncing
        }
        return nil
    }
    #endif

    // MARK: - Loading spinner

    /// Over playback only: the Next Up screen shows its own progress.
    private var isLoadingSpinnerActive: Bool {
        viewModel.isWaitingToPlay && !viewModel.showNextUpScreen
    }

    #if os(iOS)
    /// While the iPhone and iPad controls show, the spinner takes the
    /// play/pause button's place instead.
    private var loadingSpinnerSitsInControls: Bool {
        !viewModel.isStartingPlayback && viewModel.showControls
    }
    #endif

    /// Centered on the picture: above the fold in the tabletop posture, and
    /// on tvOS below the player menu's panel while it is open.
    private var loadingSpinner: some View {
        ZStack {
            #if os(iOS)
            if showsLoadingSpinner && !loadingSpinnerSitsInControls {
                GeometryReader { proxy in
                    PlayerLoadingSpinner()
                        .frame(width: proxy.size.width, height: pictureHeight(in: proxy))
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
            #else
            if showsLoadingSpinner {
                PlayerLoadingSpinner()
                    .padding(.top, viewModel.isHUDPresented ? Self.playerMenuPanelBottom : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
            #endif
        }
        #if os(iOS)
        // Moves with the controls' own fade.
        .animation(.easeOut(duration: 0.18), value: loadingSpinnerSitsInControls)
        #else
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: viewModel.isHUDPresented)
        #endif
        .allowsHitTesting(false)
    }

    #if os(iOS)
    private func pictureHeight(in proxy: GeometryProxy) -> CGFloat {
        guard let tabletopLayout else { return proxy.size.height }
        let videoMaxY = tabletopLayout.videoMaxY - proxy.frame(in: .global).minY
        return min(max(videoMaxY, 0), proxy.size.height)
    }
    #endif

    // MARK: - Buffering pill

    /// The buffering prompt or undo pill is drawn. Over playback only: the Next
    /// Up screen's own controls own the input there.
    private var showsBufferingPill: Bool {
        viewModel.showBufferingPill && !viewModel.showNextUpScreen
    }

    #if os(tvOS)
    /// A starting load mounts neither the press capture nor the controls, so
    /// a buffering pill gets a Select-only sink of its own then.
    private var capturesSelectForBufferingPillWhileLoading: Bool {
        viewModel.isStartingPlayback && showsBufferingPill && !viewModel.isHUDPresented
    }

    /// Root Select acts on the pill: a press capture is mounted and no seek
    /// session claims Select first.
    private var bufferingPillIsSelectTarget: Bool {
        if capturesSelectForBufferingPillWhileLoading { return true }
        return !viewModel.isStartingPlayback && !viewModel.isHUDPresented && !viewModel.showControls &&
            !viewModel.isHoldSeeking
    }

    /// One focus owner at a time (docs/tvos-focus.md), as for the intro pill.
    /// With the controls hidden, or a load starting, a press capture owns the
    /// remote and routes Select to the pill, so the pill is not focusable. With
    /// the transport up it is ordinary buttons in the native focus graph, and
    /// Down moves on to the scrubber while its timer runs. It also leaves the
    /// graph during a timeline scrub, so a drag that drifts upward cannot land
    /// here and cancel the scrub, and while the player menu, whose focus graph
    /// owns the top of the screen, is open.
    private var bufferingPillTakesFocus: Bool {
        viewModel.showControls && !viewModel.isStartingPlayback && !viewModel.isHUDPresented &&
            !viewModel.isHoldSeeking && !isTimelineScrubbing
    }

    /// Left or Right while the buffering prompt is the Select target: picks
    /// Lower quality or Keep quality. True when the press was the prompt's.
    private func moveBufferingSelectTarget(_ direction: TVPressCaptureView.ArrowDirection) -> Bool {
        guard bufferingPillIsSelectTarget, showsBufferingPill, viewModel.bufferingPill?.kind == .prompt else {
            return false
        }
        switch direction {
        case .left, .right:
            // The prompt's buttons mirror in RTL; presses are physical.
            let towardLeading = (direction == .left) == (layoutDirection == .leftToRight)
            bufferingSelectTarget = towardLeading ? .primary : .secondary
        case .up, .down: return false
        }
        return true
    }

    /// Select at the player root: the prompt's chosen button, or the pill's
    /// primary action.
    private func selectBufferingTarget() {
        if bufferingSelectTarget == .secondary, viewModel.bufferingPill?.kind == .prompt {
            viewModel.selectBufferingKeep()
        } else {
            viewModel.selectBufferingPrimary()
        }
    }

    @ViewBuilder
    private var tvBufferingPill: some View {
        if showsBufferingPill, let pill = viewModel.bufferingPill {
            TVBufferingQualityPill(
                pill: pill,
                selectTarget: bufferingPillIsSelectTarget ? bufferingSelectTarget : nil,
                focus: $focusedBufferingAction,
                onPrimary: { viewModel.selectBufferingPrimary() },
                onSecondary: { viewModel.selectBufferingKeep() }
            )
            .disabled(!bufferingPillTakesFocus)
            // Its own focus region, sized to the card: Left and Right move
            // between its buttons, and Down leaves it for the transport.
            .focusSection()
            // The top-trailing corner, below any notice.
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, SiloTheme.safePadding)
            .transition(.move(edge: .top).combined(with: .opacity))
            .playerNoticeStackPill()
        }
    }
    #else
    @ViewBuilder
    private var mobileBufferingPill: some View {
        if showsBufferingPill, let pill = viewModel.bufferingPill {
            MobileBufferingQualityPill(
                pill: pill,
                onPrimary: { viewModel.selectBufferingPrimary() },
                onSecondary: { viewModel.selectBufferingKeep() }
            )
            // The top-trailing corner, below any notice.
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, SiloTheme.safePadding)
            .transition(.move(edge: .top).combined(with: .opacity))
            .playerNoticeStackPill()
        }
    }
    #endif

    #if os(tvOS)
    /// Where the open player menu's panel ends. The buffering pill and the
    /// subtitle-sync card sit below it so they never cover its tabs.
    private static let playerMenuPanelBottom: CGFloat = 560
    #else
    /// Where the top bar ends while it shows: two rows in portrait, one in
    /// landscape. The buffering pill, the subtitle-sync card, and the volume
    /// chip sit below it.
    static func topBarBottom(portrait: Bool) -> CGFloat {
        portrait ? 112 : 64
    }
    #endif

    /// The sync card for a subtitle sync this viewer started, in the
    /// top-trailing corner. On iOS it moves below the top bar while the
    /// controls show (two rows tall in portrait, one in landscape); on tvOS
    /// it stays clear of the overscan margin.
    @ViewBuilder
    private var subtitleSyncIndicator: some View {
        if let notice = viewModel.subtitleSync.notice {
            #if os(tvOS)
            // Below the player menu's panel while it is open, so the card
            // never covers its Options column.
            SubtitleSyncIndicator(notice: notice)
                .padding(.top, viewModel.isHUDPresented ? Self.playerMenuPanelBottom : 60)
                .padding(.trailing, 80)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .transition(.opacity)
            #else
            GeometryReader { proxy in
                let portrait = proxy.size.width < proxy.size.height
                SubtitleSyncIndicator(notice: notice) {
                    viewModel.subtitleSync.dismissNotice()
                }
                .padding(.top, viewModel.shouldShowMobilePlayerChrome ? Self.topBarBottom(portrait: portrait) : 12)
                .padding(.trailing, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .animation(.easeOut(duration: 0.2), value: viewModel.shouldShowMobilePlayerChrome)
            }
            .transition(.opacity)
            #endif
        }
    }

    #if !os(tvOS)
    /// Tap-to-reveal close control while loading and on Next Up, in
    /// the same spot, size and glass style as the close button in
    /// `MobilePlayerControls`' top strip so the two read as one control.
    private var loadingCloseButton: some View {
        HStack {
            Button(action: { dismissPlayer() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
            }
            .buttonStyle(MobilePlayerGlassButtonStyle())
            .accessibilityLabel(Text(.playerClosePlayer))
            .accessibilityIdentifier("player.close")

            Spacer()
        }
        .padding(.horizontal)
        .padding(.top)
        .transition(.opacity)
        // Nothing is playing behind an error, so its close button stays up
        // instead of waiting for a tap that reveals the transport chrome.
        .modifier(MobilePlayerChromeVisibility(
            isVisible: viewModel.shouldShowMobilePlayerChrome || viewModel.error != nil
        ))
    }
    #endif

    @ViewBuilder
    private func errorView(_ error: String) -> some View {
        #if os(tvOS)
        TVPlayerErrorCard(
            message: error,
            retryTitle: viewModel.errorIsRetryable ? viewModel.retryButtonTitle : nil,
            onRetry: { viewModel.retry() },
            onGoBack: { dismissPlayer() }
        )
        #else
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color.siloError)

            Text(error)
                .font(.siloBody)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            HStack(spacing: 16) {
                if viewModel.errorIsRetryable {
                    Button(viewModel.retryButtonTitle) {
                        viewModel.retry()
                    }
                    .siloPrimaryButton()
                    .frame(minWidth: 140)
                }

                Button(.playerGoBack) { dismissPlayer() }
                    .siloPrimaryButton()
                    .frame(minWidth: 140)
            }
        }
        #endif
    }
}

/// Holds the player's view model for the life of the presentation.
/// `StateObject` evaluates its initial value once; a `State` initial value
/// would build a `PlayerViewModel` (an AetherEngine plus an audio-session
/// claim) on every `PlayerView` init.
private final class PlayerViewModelBox: ObservableObject {
    @Published var model: PlayerViewModel

    init(_ model: PlayerViewModel) {
        self.model = model
    }
}

/// Subtitle overlay. It reads the playback clock, so clock ticks re-render
/// this layer rather than the player shell.
private struct PlayerSubtitleLayer: View {
    let viewModel: PlayerViewModel

    var body: some View {
        AetherSubtitleOverlay(
            engine: viewModel.aetherEngine,
            assSubtitles: viewModel.assSubtitles,
            cueHold: viewModel.subtitleCueHold,
            sourceTime: viewModel.currentTime,
            primaryUsesMovieTimeline: viewModel.subtitleUsesMovieTimeline(viewModel.selectedSubtitleId),
            secondaryUsesMovieTimeline: viewModel.subtitleUsesMovieTimeline(viewModel.selectedSecondarySubtitleId, slot: .secondary),
            livePrimaryCues: viewModel.selectedSubtitleId.map(SubtitleTrackIdSpace.isAILive) == true
                ? viewModel.livePrimarySubtitleCues
                : [],
            liveSecondaryCues: viewModel.selectedSecondarySubtitleId.map(SubtitleTrackIdSpace.isAILive) == true
                ? viewModel.liveSecondarySubtitleCues
                : [],
            appearance: viewModel.settings.effectiveSubtitleAppearance,
            subtitleSyncMs: viewModel.settings.subtitleSyncMs
        )
    }
}

private let playerNextUpMainScrollTarget = "player-next-up-main"
private let playerNextUpOnDeckScrollTarget = "player-next-up-on-deck"

private enum PlayerNextUpFocusTarget: Hashable {
    case playNow
    case pickAnother
    case keepWatching
    case close
    case autoPlay
    case stopShuffling
}

#if os(tvOS)
/// Sets Keep Watching and Exit Playback side by side when both fit the
/// proposed width at their ideal sizes, and stacks them, leading-aligned,
/// when they do not. `ViewThatFits` would build a separate copy of each
/// button per arrangement; here both arrangements place the same two
/// buttons, so a change of arrangement (Keep Watching leaving when the
/// episode ends) never replaces the focused button.
private struct TVNextUpSecondaryActionsLayout: Layout {
    var rowSpacing: CGFloat = 20
    var columnSpacing: CGFloat = 18

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = idealSizes(of: subviews)
        if fitsSideBySide(sizes, in: proposal) {
            return CGSize(width: rowWidth(of: sizes), height: sizes.map(\.height).max() ?? 0)
        }
        let gaps = columnSpacing * CGFloat(max(sizes.count - 1, 0))
        return CGSize(width: sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).reduce(0, +) + gaps)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = idealSizes(of: subviews)
        let sideBySide = fitsSideBySide(sizes, in: proposal)
        var x = bounds.minX
        var y = bounds.minY
        for (subview, size) in zip(subviews, sizes) {
            if sideBySide {
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
                x += size.width + rowSpacing
            } else {
                subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
                y += size.height + columnSpacing
            }
        }
    }

    private func idealSizes(of subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    private func rowWidth(of sizes: [CGSize]) -> CGFloat {
        sizes.map(\.width).reduce(0, +) + rowSpacing * CGFloat(max(sizes.count - 1, 0))
    }

    private func fitsSideBySide(_ sizes: [CGSize], in proposal: ProposedViewSize) -> Bool {
        guard let width = proposal.width else { return true }
        return rowWidth(of: sizes) <= width
    }
}
#endif

struct PlayerNextUpScreen: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void
    var onStopShuffling: () -> Void = {}
    @FocusState private var focusedTarget: PlayerNextUpFocusTarget?
    @State private var didRequestInitialActionFocus = false
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.locale) private var locale

    #if os(tvOS)
    @Namespace private var defaultFocusNamespace
    #endif

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.ignoresSafeArea()
                    #if os(iOS)
                    // A background tap reveals/dismisses the close button
                    // without intercepting Play Now, Back, or Auto Play.
                    .onTapGesture { viewModel.toggleControls() }
                    #endif
                #if !os(iOS)
                backgroundImage
                #endif

                #if os(tvOS)
                ScrollView(.vertical, showsIndicators: false) {
                    screenContent(columnWidth: contentColumnWidth(for: proxy))
                    .padding(.horizontal, horizontalPadding)
                    .padding(.top, verticalTopPadding)
                    .padding(.bottom, verticalBottomPadding)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .defaultScrollAnchor(.top)
                .scrollClipDisabled()
                .transformAnchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) {
                    $0.viewport = $1
                }
                #else
                PlayerNextUpMobileLayout {
                    miniPlayerPane
                } panel: { compact in
                    mobileNextUpPanel(compact: compact)
                        .anchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) { .init(actions: $0) }
                }
                .padding(.top, MobilePlayerChromeVisibility.topClearance)
                #endif
            }
            #if os(iOS)
            // Artwork is decoration, not a sibling allowed to enlarge this
            // ZStack's ideal size. Pin the entire screen to the real viewport.
            .frame(width: proxy.size.width, height: proxy.size.height)
            .background { backgroundImage }
            .clipped()
            #endif
        }
        #if os(tvOS)
        .ignoresSafeArea()
        #endif
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpCountdownSeconds)
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpEpisode)
        .animation(.easeInOut(duration: 0.2), value: viewModel.nextUpCarouselItems)
        #if os(tvOS)
        .onAppear(perform: requestInitialActionFocusIfNeeded)
        .onChange(of: viewModel.nextUpEpisode?.contentId) { _, _ in
            requestInitialActionFocusIfNeeded()
        }
        #endif
    }

    #if os(tvOS)
    private func screenContent(columnWidth: CGFloat) -> some View {
        VStack(spacing: sectionSpacing) {
            mainContent(columnWidth: columnWidth)
                .id(playerNextUpMainScrollTarget)

            if !viewModel.nextUpCarouselItems.isEmpty {
                // MediaRow insets its header and cards by the safe padding,
                // so widen its frame by that inset to share the hero's edges.
                onDeckSection
                    .frame(width: columnWidth + SiloTheme.safePadding * 2)
                    .id(playerNextUpOnDeckScrollTarget)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .focusScope(defaultFocusNamespace)
    }
    #endif

    @ViewBuilder
    private var backgroundImage: some View {
        if let artwork = backgroundArtwork {
            AsyncImageView(url: artwork.url, thumbhash: artwork.thumbhash)
                .scaledToFill()
                .blur(radius: 44)
                .scaleEffect(1.12)
                .opacity(0.18)
                .overlay(Color.black.opacity(0.78))
                .ignoresSafeArea()
        }
    }

    #if os(tvOS)
    private func mainContent(columnWidth: CGFloat) -> some View {
        // Split the column on the On Deck card grid: the preview spans the
        // first two cards and the panel starts at the third.
        let previewWidth = onDeckCardWidth * 2 + tvCardSpacing
        return HStack(alignment: .center, spacing: tvCardSpacing) {
            miniPlayerPane
                .frame(width: previewWidth)
            nextUpPanel
                .frame(width: columnWidth - previewWidth - tvCardSpacing, alignment: .leading)
        }
        .frame(width: columnWidth)
    }
    #endif

    #if !os(tvOS)
    func mobileNextUpPanel(compact: Bool = false) -> some View {
        VStack(spacing: compact ? 6 : 10) {
            // Keep every action reachable below the rotation bar's reserved area
            // on short landscape screens. Only the redundant eyebrow is omitted.
            if let scopeLabel = viewModel.shuffleState?.scopeLabel {
                shuffleBadge(scopeLabel)
            }
            if !compact { eyebrow }
            if let episode = viewModel.nextUpEpisode {
                metadata(for: episode, compact: true)
            } else if viewModel.isLoadingNextUpEpisode {
                Text(loadingLabel)
                    .font(.callout)
                    .foregroundStyle(.white)
            } else {
                Text(finishedHeadline)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
            }
            actionRow(hasNextEpisode: viewModel.nextUpEpisode != nil, compact: compact)
            shuffleActionErrorText
            if viewModel.nextUpEpisode != nil {
                if !compact { autoPlayFooter }
            } else if !viewModel.isLoadingNextUpEpisode, let finishedMessage {
                Text(finishedMessage)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.center)
    }
    #endif

    private var miniPlayerPane: some View {
        Color.clear
        .aspectRatio(16 / 9, contentMode: .fit)
        .anchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) { .init(bounds: $0) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var nextUpPanel: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            if let scopeLabel = viewModel.shuffleState?.scopeLabel {
                shuffleBadge(scopeLabel)
            }
            eyebrow

            if let episode = viewModel.nextUpEpisode {
                nextEpisodeContent(episode)
            } else if viewModel.isLoadingNextUpEpisode {
                loadingContent
            } else {
                finishedContent
            }
        }
        .multilineTextAlignment(isTV ? .leading : .center)
    }

    private var eyebrow: some View {
        Text(statusLabel)
            .font(.system(size: eyebrowSize, weight: .semibold))
            .textCase(.uppercase)
            .foregroundStyle(.white.opacity(0.52))
    }

    private func nextEpisodeContent(_ episode: PlayerNextUpEpisode) -> some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            metadata(for: episode)
            actionRow(hasNextEpisode: true)
            shuffleActionErrorText
            autoPlayFooter
        }
    }

    /// "Shuffling Movies", "Shuffling Breaking Bad · Season 2".
    private func shuffleBadge(_ scopeLabel: String) -> some View {
        Label(.upNextShuffling(scopeLabel), systemImage: "shuffle")
            .font(.system(size: captionSize, weight: .semibold))
            .foregroundStyle(.white.opacity(0.78))
            .lineLimit(1)
            .padding(.horizontal, isTV ? 18 : 12)
            .padding(.vertical, isTV ? 8 : 5)
            .background(.white.opacity(0.1), in: Capsule())
    }

    @ViewBuilder
    private var shuffleActionErrorText: some View {
        if let message = viewModel.shuffleActionError {
            Text(message)
                .font(.system(size: captionSize, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    /// The auto-play toggle, with Stop shuffling beside it during a shuffle.
    private var autoPlayFooter: some View {
        HStack(spacing: isTV ? 12 : 4) {
            autoPlayToggle
            if viewModel.shuffleState != nil {
                stopShufflingButton
            }
        }
    }

    private var stopShufflingButton: some View {
        Button(action: onStopShuffling) {
            Text(.upNextStopShuffling)
                .font(.system(size: captionSize, weight: .semibold))
        }
        .buttonStyle(AutoPlayToggleButtonStyle())
        .accessibilityIdentifier("next-up-stop-shuffling")
        #if os(tvOS)
        .focused($focusedTarget, equals: .stopShuffling)
        // Down is left to the focus engine, which enters On Deck at its
        // first card, as it does from the actions row.
        .onMoveCommand { direction in
            if direction == .up {
                focusPreferredAction()
            }
        }
        #endif
    }

    private var loadingContent: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            HStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(isTV ? 1.35 : 1.0)
                Text(loadingLabel)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundStyle(.white)
            }
            actionRow(hasNextEpisode: false)
        }
    }

    private var finishedContent: some View {
        VStack(alignment: isTV ? .leading : .center, spacing: panelSpacing) {
            Text(finishedHeadline)
                .font(.system(size: titleSize, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(2)
            if let finishedMessage {
                Text(finishedMessage)
                    .font(.system(size: bodySize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: 560, alignment: isTV ? .leading : .center)
            }
            actionRow(hasNextEpisode: false)
        }
    }

    private func metadata(for episode: PlayerNextUpEpisode, compact: Bool = false) -> some View {
        VStack(alignment: isTV ? .leading : .center, spacing: isTV ? 12 : 7) {
            if let episodeLabel = episode.episodeLabel {
                if let seriesTitle = episode.seriesTitle, !seriesTitle.isEmpty {
                    Text(seriesTitle)
                        .font(.system(size: seriesTitleSize, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }

                HStack(spacing: 10) {
                    Text(episodeLabel)
                        .foregroundStyle(.white.opacity(0.62))
                    if let title = episode.shownTitle {
                        Text(title)
                            .foregroundStyle(.white)
                    }
                }
                .font(.system(size: subtitleSize, weight: .semibold))
                .lineLimit(compact ? 1 : 2)
                .multilineTextAlignment(isTV ? .leading : .center)
            } else {
                // A shuffled movie has no series or episode line; its own
                // title heads the card.
                Text(episode.title)
                    .font(.system(size: seriesTitleSize, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(compact ? 1 : 2)
            }

            let metadataLine = episodeMetadataLine(for: episode)
            if !compact && !metadataLine.isEmpty {
                Text(metadataLine)
                    .font(.system(size: captionSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.46))
            }

            if !compact,
               !(episode.isEpisode && EpisodeSpoilerPreferences.shared.settings.hidesOverview(for: episode.watchState)),
               let overview = episode.overview, !overview.isEmpty {
                Text(overview)
                    .font(.system(size: bodySize))
                    .lineLimit(isTV ? 3 : 2)
                    .multilineTextAlignment(isTV ? .leading : .center)
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(maxWidth: 620, alignment: isTV ? .leading : .center)
            }
        }
    }

    @ViewBuilder
    private func actionRow(hasNextEpisode: Bool, compact: Bool = false) -> some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 18) {
            // Reserve enough room for the primary pill's focused scale and
            // outer focus outline so the countdown never overlaps it.
            HStack(spacing: 56) {
                if hasNextEpisode {
                    Button(action: { viewModel.playNextEpisodeNow() }) {
                        HStack(spacing: 18) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 32, weight: .bold))
                            Text(.upNextPlayNow)
                                .font(.system(size: 30, weight: .semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .frame(minWidth: 220)
                    }
                    .buttonStyle(TVPillButtonStyle(kind: .primary))
                    .disabled(viewModel.isStartingNextUp)
                    .focused($focusedTarget, equals: .playNow)
                    .prefersDefaultFocus(true, in: defaultFocusNamespace)
                }

                if let seconds = viewModel.nextUpCountdownSeconds {
                    CountdownRing(seconds: seconds, totalSeconds: viewModel.nextUpCountdownTotalSeconds)
                }
            }

            // Pick Another has a row of its own: beside the longer Play Next
            // Up translations it ran off the screen. Down from Play Next Up
            // reaches it natively, and Down again reaches the row below.
            if hasNextEpisode && viewModel.shuffleState != nil {
                Button(action: { viewModel.pickAnotherShufflePick() }) {
                    HStack(spacing: 16) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 26, weight: .semibold))
                        Text(.upNextPickAnother)
                            .font(.system(size: 26, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(minWidth: 250)
                }
                .buttonStyle(TVPillButtonStyle(kind: .secondary))
                // Not disabled while a pick is replaced: a disabled button
                // loses tvOS focus, and repeat presses are ignored.
                .disabled(!viewModel.canPickAnotherShufflePick)
                .focused($focusedTarget, equals: .pickAnother)
                // Side by side, Exit Playback can sit past Pick Another's
                // trailing edge; a full-width section still takes its Up.
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
            }

            // Keep Watching and Exit Playback share a row when both fit the
            // panel; longer translations stack them instead of running past
            // the screen edge.
            TVNextUpSecondaryActionsLayout {
                tvKeepWatchingButton(hasNextEpisode: hasNextEpisode)
                // Exit Playback ends the row in either arrangement, so it
                // hands Down to the row below. Side by side, Down from Keep
                // Watching reaches the auto-play toggle natively.
                tvExitButton(hasNextEpisode: hasNextEpisode)
                    .onMoveCommand(perform: focusBelowActions(on:))
            }
        }
        #else
        VStack(spacing: compact ? 6 : 10) {
            if hasNextEpisode && viewModel.shuffleState != nil {
                // Pick Another shares Play Next Up's line when both labels
                // fit; longer labels give it a line of its own rather than
                // truncate Play Next Up.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        mobilePlayNextUpButton(compact: compact)
                        mobilePickAnotherButton(compact: compact)
                        mobileCountdownRing
                    }
                    VStack(spacing: compact ? 6 : 10) {
                        HStack(spacing: 12) {
                            mobilePlayNextUpButton(compact: compact)
                            mobileCountdownRing
                        }
                        mobilePickAnotherButton(compact: compact, stacked: true)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    if hasNextEpisode {
                        mobilePlayNextUpButton(compact: compact)
                    }
                    mobileCountdownRing
                }
            }

            if compact && hasNextEpisode && viewModel.shuffleState == nil {
                // The toggle shares the buttons' line when everything fits.
                // Longer translations move it to its own line rather than
                // truncate a button.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        secondaryActions(compact: compact)
                        // Keep Watching stretches, so the toggle claims its
                        // width before it.
                        autoPlayToggle.layoutPriority(1)
                    }
                    VStack(spacing: 6) {
                        secondaryActionRow(compact: compact)
                        autoPlayFooter
                    }
                }
            } else {
                secondaryActionRow(compact: compact)
            }
            // With Stop shuffling beside it, the footer needs its own line.
            if compact && hasNextEpisode && viewModel.shuffleState != nil { autoPlayFooter }
        }
        .font(.callout)
        .lineLimit(1)
        .frame(maxWidth: compact ? 560 : 380)
        #endif
    }

    #if os(tvOS)
    @ViewBuilder
    private func tvKeepWatchingButton(hasNextEpisode: Bool) -> some View {
        if viewModel.nextUpOffersKeepWatching {
            Button(action: { viewModel.keepWatchingCurrentEpisode() }) {
                HStack(spacing: 16) {
                    Image(systemName: "rectangle.inset.filled")
                        .font(.system(size: 25, weight: .semibold))
                    Text(.upNextKeepWatching)
                        .font(.system(size: 26, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .frame(minWidth: 250)
            }
            .buttonStyle(TVPillButtonStyle(kind: .secondary))
            .disabled(viewModel.isStartingNextUp)
            .focused($focusedTarget, equals: .keepWatching)
            .prefersDefaultFocus(!hasNextEpisode, in: defaultFocusNamespace)
        }
    }

    private func tvExitButton(hasNextEpisode: Bool) -> some View {
        Button(action: onClose) {
            HStack(spacing: 16) {
                Image(systemName: "xmark")
                    .font(.system(size: 24, weight: .semibold))
                Text(.upNextClose)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            // Grows for longer translations ("Schließen").
            .frame(minWidth: 120)
        }
        .buttonStyle(TVPillButtonStyle(kind: .secondary))
        .focused($focusedTarget, equals: .close)
        .prefersDefaultFocus(!hasNextEpisode && !viewModel.nextUpOffersKeepWatching, in: defaultFocusNamespace)
    }
    #endif

    #if !os(tvOS)
    private func mobilePlayNextUpButton(compact: Bool) -> some View {
        Button(action: { viewModel.playNextEpisodeNow() }) {
            Label(.upNextPlayNow, systemImage: "play.fill")
                .frame(maxWidth: .infinity, minHeight: compact ? 24 : 44)
        }
        .siloPrimaryButton(isLoading: viewModel.isStartingNextUp)
        .frame(minHeight: 44)
        .accessibilityIdentifier("next-up-play-now")
    }

    private func mobilePickAnotherButton(compact: Bool, stacked: Bool = false) -> some View {
        Button(action: { viewModel.pickAnotherShufflePick() }) {
            Label(.upNextPickAnother, systemImage: "shuffle")
                .frame(maxWidth: stacked ? .infinity : nil, minHeight: compact ? 24 : 44)
        }
        .siloSecondaryButton()
        .frame(minHeight: 44)
        // On a shared line, its full label; Play Next Up takes the rest.
        // iOS 18's secondary style would otherwise split the line evenly.
        .fixedSize(horizontal: !stacked, vertical: false)
        .disabled(!viewModel.canPickAnotherShufflePick)
        .accessibilityIdentifier("next-up-pick-another")
    }

    @ViewBuilder
    private var mobileCountdownRing: some View {
        if let seconds = viewModel.nextUpCountdownSeconds {
            CountdownRing(seconds: seconds, totalSeconds: viewModel.nextUpCountdownTotalSeconds)
        }
    }

    /// Keep Watching and Exit Playback share a line, or stack when a
    /// translation is too long for both to show in full.
    private func secondaryActionRow(compact: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { secondaryActions(compact: compact) }
            VStack(spacing: compact ? 6 : 10) { secondaryActions(compact: compact, stacked: true) }
        }
    }

    @ViewBuilder
    private func secondaryActions(compact: Bool, stacked: Bool = false) -> some View {
        if viewModel.nextUpOffersKeepWatching {
            Button(action: { viewModel.keepWatchingCurrentEpisode() }) {
                Text(.upNextKeepWatching)
                    .frame(maxWidth: .infinity, minHeight: compact ? 24 : 44)
            }
            .siloSecondaryButton()
            .frame(minHeight: 44)
            .disabled(viewModel.isStartingNextUp)
        }
        Button(action: onClose) {
            Label(.upNextClose, systemImage: "xmark")
                .frame(maxWidth: stacked ? .infinity : nil, minHeight: compact ? 24 : 44)
        }
        .siloSecondaryButton()
        .frame(minHeight: 44)
        // On a shared line, claim the full label width before the auto-play
        // toggle and Keep Watching; an even split would truncate it. Fixed,
        // because iOS 18's secondary style stretches and would otherwise
        // take the whole line.
        .fixedSize(horizontal: !stacked, vertical: false)
        .layoutPriority(stacked ? 0 : 2)
    }
    #endif

    private var autoPlayToggle: some View {
        Button {
            viewModel.setNextUpAutoPlayEnabled(!viewModel.settings.autoPlayNextEpisode)
        } label: {
            Text(viewModel.settings.autoPlayNextEpisode ? LocalizedStringResource.upNextAutoPlayOn : .upNextAutoPlayOff)
                .font(.system(size: captionSize, weight: .semibold))
        }
        .buttonStyle(AutoPlayToggleButtonStyle())
        #if os(tvOS)
        .focused($focusedTarget, equals: .autoPlay)
        .onMoveCommand { direction in
            if direction == .up {
                focusPreferredAction()
            }
        }
        #endif
    }

    private var onDeckSection: some View {
        MediaRow(
            title: AppLanguage.string(.upNextOnDeck, locale: locale),
            items: viewModel.nextUpCarouselItems.map(\.sectionItem),
            onItemTap: playOnDeckItem(contentId:),
            showProgress: true,
            icon: "play.circle.fill",
            layout: .thumbnail,
            usesProvidedThumbnailTapAction: onDeckUsesProvidedThumbnailTapAction,
            // The panel sits above the third card, so a geometric Down entry
            // would skip the first. Let the focus engine enter the row and
            // land on its first card instead of redirecting the move, and
            // scroll the strip home on exit so that card is loaded next time.
            prefersDefaultFocusOnFirstItem: true,
            scrollsToFirstItemWhenFocusLeaves: true,
            onMoveUp: focusAboveOnDeck
        )
    }

    private var onDeckUsesProvidedThumbnailTapAction: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    private var statusLabel: LocalizedStringResource {
        if viewModel.nextUpEpisode == nil && !viewModel.isLoadingNextUpEpisode {
            return viewModel.nextUpScreenVideoEnded || viewModel.nextUpFinishedTitle != nil
                ? .upNextHeadingFinished : .upNextHeadingNothing
        }
        if viewModel.shuffleState != nil { return .upNextHeadingShuffle }
        return viewModel.nextUpScreenVideoEnded ? .upNextHeadingEnded : .upNextHeading
    }

    private var loadingLabel: LocalizedStringResource {
        viewModel.shuffleState != nil ? .upNextPicking : .upNextFinding
    }

    /// "You've finished Andor" after a finale or a movie; otherwise the
    /// screen only says playback ended or is about to.
    private var finishedHeadline: LocalizedStringResource {
        if let title = viewModel.nextUpFinishedTitle {
            return .upNextFinishedTitle(title)
        }
        return viewModel.nextUpScreenVideoEnded ? .upNextEndOfPlayback : .upNextAlmostFinished
    }

    private var finishedMessage: LocalizedStringResource? {
        if viewModel.shuffleState != nil {
            if viewModel.nextUpStartError != nil {
                return .upNextStartPickFailed
            }
            return .upNextShuffleDone
        }
        return episodeFinishedMessage
    }

    private var episodeFinishedMessage: LocalizedStringResource? {
        #if os(iOS)
        if viewModel.nextUpStartError != nil {
            return .upNextStartFailed
        }
        if viewModel.nextUpLookupError != nil {
            return .upNextLookupFailedAlone
        }
        return viewModel.nextUpFinishedItemIsEpisode ? .upNextNoNext : nil
        #else
        if let startError = viewModel.nextUpStartError {
            return viewModel.nextUpCarouselItems.isEmpty
                ? .upNextStartFailedWithError(startError)
                : .upNextStartFailedWithErrorOnDeck(startError)
        }
        if viewModel.nextUpLookupError != nil {
            return .upNextLookupFailed
        }
        if !viewModel.nextUpFinishedItemIsEpisode {
            return viewModel.nextUpCarouselItems.isEmpty ? nil : .upNextPickFromOnDeck
        }
        if viewModel.nextUpCarouselItems.isEmpty {
            return .upNextNoNext
        }
        return .upNextNoNextOnDeck
        #endif
    }

    private func focusPreferredAction() {
        focusedTarget = preferredActionFocusTarget
    }

    private func focusBelowActions() {
        // Without the Auto-play toggle, Down enters On Deck natively.
        guard viewModel.nextUpEpisode != nil else { return }
        focusedTarget = .autoPlay
    }

    #if os(tvOS)
    private func focusBelowActions(on direction: MoveCommandDirection) {
        if direction == .down {
            focusBelowActions()
        }
    }
    #endif

    private func focusAboveOnDeck() {
        if viewModel.nextUpEpisode != nil {
            focusedTarget = .autoPlay
            return
        }
        focusPreferredAction()
    }

    private func requestInitialActionFocusIfNeeded() {
        guard !didRequestInitialActionFocus else { return }
        guard viewModel.nextUpEpisode != nil || !viewModel.isLoadingNextUpEpisode else { return }
        didRequestInitialActionFocus = true

        Task { @MainActor in
            await Task.yield()
            focusedTarget = preferredActionFocusTarget
        }
    }

    private var preferredActionFocusTarget: PlayerNextUpFocusTarget {
        if viewModel.nextUpEpisode != nil {
            return .playNow
        }
        if viewModel.nextUpOffersKeepWatching {
            return .keepWatching
        }
        return .close
    }

    private func playOnDeckItem(contentId: String) {
        guard let item = viewModel.nextUpCarouselItems.first(where: { $0.contentId == contentId }) else {
            return
        }
        viewModel.playOnDeckItemNow(item)
    }

    private var backgroundArtwork: (url: String, thumbhash: String?)? {
        if let url = viewModel.nextUpEpisode?.stillUrl {
            return (url, viewModel.nextUpEpisode?.stillThumbhash)
        }
        if let item = viewModel.nextUpCarouselItems.first,
           let url = item.artworkUrl {
            return (url, item.artworkThumbhash)
        }
        return nil
    }

    private func episodeMetadataLine(for episode: PlayerNextUpEpisode) -> String {
        var parts: [String] = []
        // A date-labeled series (sports) already names the episode by its
        // air date in the label above.
        if !EpisodeLabel.labelsByAirDate(episode.episodeLabels),
           let airDate = episode.airDate, !airDate.isEmpty {
            parts.append(formatAirDate(airDate))
        }
        if let runtime = MediaTextFormatting.runtime(minutes: episode.runtime) {
            parts.append(runtime)
        }
        return parts.joined(separator: " · ")
    }

    /// A calendar date, the same day in every time zone.
    private func formatAirDate(_ airDate: String) -> String {
        DetailDateFormatting.abbreviatedDate(airDate) ?? airDate
    }

    /// One centered column shared by the hero and On Deck, as wide as four
    /// On Deck cards so a full row fills it edge to edge. The cap leaves room
    /// for MediaRow's inset; Large cards are too wide for four to fit, so the
    /// fourth card runs past the column like any other rail.
    private func contentColumnWidth(for proxy: GeometryProxy) -> CGFloat {
        let fourCards = onDeckCardWidth * 4 + tvCardSpacing * 3
        let available = proxy.size.width - (horizontalPadding + SiloTheme.safePadding) * 2
        return min(available, fourCards)
    }

    /// Matches EpisodeThumbCard, which scales with the Poster Size setting.
    private var onDeckCardWidth: CGFloat {
        SiloTheme.thumbnailCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    private var isTV: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    /// Matches MediaRow's tvOS card spacing.
    private let tvCardSpacing: CGFloat = 40
    private var horizontalPadding: CGFloat { isTV ? 80 : 24 }
    private var verticalTopPadding: CGFloat { isTV ? 112 : 24 }
    private var verticalBottomPadding: CGFloat { isTV ? 260 : 24 }
    private var sectionSpacing: CGFloat { isTV ? 34 : 22 }
    private var panelSpacing: CGFloat { isTV ? 22 : 14 }
    private var eyebrowSize: CGFloat { isTV ? 18 : 12 }
    private var titleSize: CGFloat { isTV ? 42 : 26 }
    private var seriesTitleSize: CGFloat { isTV ? 34 : 22 }
    private var subtitleSize: CGFloat { isTV ? 25 : 17 }
    private var bodySize: CGFloat { isTV ? 22 : 15 }
    private var captionSize: CGFloat { isTV ? 19 : 13 }
}

private struct AutoPlayToggleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AutoPlayToggleButtonBody(configuration: configuration)
    }
}

private struct AutoPlayToggleButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .foregroundStyle(.white.opacity(isFocused ? 0.92 : 0.54))
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .overlay(
                Capsule()
                    .stroke(.white.opacity(isFocused ? 0.55 : 0), lineWidth: 1.5)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : (isFocused ? 1.04 : 1.0))
            #if os(tvOS)
            .focusEffectDisabled()
            #endif
            .animation(SiloTheme.springAnimation, value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }
}

private struct CountdownRing: View {
    let seconds: Int
    let totalSeconds: Int

    var body: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.12), lineWidth: 3)
            Circle()
                .trim(from: 0, to: progress)
                .stroke(.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(verbatim: LocaleFormat.integer(seconds))
                .font(.system(size: textSize, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: ringSize, height: ringSize)
        .accessibilityLabel(Text(.upNextPlayingNextIn(seconds)))
    }

    private var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return max(0, min(1, Double(seconds) / Double(totalSeconds)))
    }

    private var ringSize: CGFloat {
        #if os(tvOS)
        58
        #else
        44
        #endif
    }

    private var textSize: CGFloat {
        #if os(tvOS)
        24
        #else
        17
        #endif
    }
}
