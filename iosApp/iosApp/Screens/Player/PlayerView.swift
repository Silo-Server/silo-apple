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
    let remoteStart: SiloRemoteStart?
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
    @State private var spinnerPlacement: MobileSpinnerPlacement = .picture
    // Touch lock removes the controls, but preserves these display choices.
    @State private var showsRemainingTime = true
    @State private var showsStats = false
    @State private var mobileBottomInset: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase
    #endif
    #if os(tvOS)
    /// The buffering prompt's buttons mirror in RTL; remote presses don't.
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var detailPlayback: TVDetailPlayback?

    init(detailPlayback: TVDetailPlayback) {
        self.init(contentId: detailPlayback.contentId, libraryId: detailPlayback.libraryId)
        self.detailPlayback = detailPlayback
    }

    /// `LiveTVStreamPlayer` owns this tune. Set when
    /// the player shows a TV channel instead of a library title.
    private var scheduled: LiveTVStreamPlayer.Scheduled?
    private var channelSession: LiveChannelSession? { scheduled?.session }
    @State private var latePause: Task<Void, Never>?
    /// Until when a skip keeps the timeline over the picture.
    @State private var skippedTimelineEnds: ContinuousClock.Instant?
    @State private var showsChannelList = false
    @State private var isChannelListHeld = false
    @State private var listOpener = LiveTVListOpener.other
    @State private var doublePlayPause = TVDoublePlayPause()

    init(scheduled: LiveTVStreamPlayer.Scheduled, onDismissRequested: @escaping () -> Void) {
        self.init(contentId: "", onDismissRequested: onDismissRequested)
        self.scheduled = scheduled
        _viewModelBox = StateObject(wrappedValue: PlayerViewModelBox(scheduled.model))
    }

    private let controlReceiver = TVControlReceiver.shared
    @State private var remoteIdentityNotice: RemotePlaybackIdentityManager.ActiveIdentity?
    @State private var isTimelinePreviewVisible = false
    @State private var timelinePreviewFade: UUID?
    @State private var timelinePreviewHideTask: Task<Void, Never>?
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
        remoteStart: SiloRemoteStart? = nil,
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
        self.remoteStart = remoteStart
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
                if let countdown = partyCountdown, viewModel.error == nil {
                    WatchPartyCountdownView(session: .shared, transition: countdown)
                } else if let error = viewModel.error {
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
                    if showsChannelCard {
                        channelCard
                    } else if !viewModel.showNextUpScreen {

                        #if os(tvOS)
                        // Focus sink with UIKit-backed press capture. Mounted
                        // whenever the transport overlay is hidden OR a seek
                        // session is active — in both cases it's the sole target
                        // for the Siri Remote.
                        //
                        // Two modes:
                        //   • Not in seek mode: Tap Left/Right = skip with
                        //     only the timeline, Up, Down or Select = reveal
                        //     the transport controls without pausing,
                        //     Hold Left/Right = enter seek mode, Hold Up/Down
                        //     = the channel list (channels only).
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
                        // (docs/tvos-focus.md).
                        if !showsChannelList && !viewModel.isStartingPlayback && !viewModel.isHUDPresented &&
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
                                        case .left: skipOverPicture(forward: false)
                                        case .right: skipOverPicture(forward: true)
                                        case .up, .down:
                                            TVControlsTiming.shared.pressed("\(direction)")
                                            viewModel.revealControls()
                                        }
                                    }
                                },
                                onArrowHoldBegin: { direction in
                                    switch direction {
                                    case .left:  viewModel.beginHoldSeek(forward: false)
                                    case .right: viewModel.beginHoldSeek(forward: true)
                                    // `TVPlayerControls` opens the list of a
                                    // channel. It outlives this view, and so
                                    // hears the button come up.
                                    case .up, .down: break
                                    }
                                },
                                onArrowHoldEnd: { direction in
                                    // Not before: the held button would carry
                                    // focus on from Pause through the controls.
                                    guard direction == .up || direction == .down,
                                          channelSession == nil, !viewModel.isHoldSeeking else { return }
                                    viewModel.revealControls()
                                },
                                onTouchSurfaceContactBegan: {
                                    handleTimelinePreviewContactBegan()
                                },
                                onTouchSurfaceContactEnded: {
                                    scheduleTimelinePreviewHide(after: TVPlayerMetrics.touchedTimelineStays)
                                },
                                onTouchSurfaceContactCancelled: {
                                    scheduleTimelinePreviewHide(after: TVPlayerMetrics.touchedTimelineStays)
                                },
                                onSelect: {
                                    viewModel.handleTVSelect(selectBufferingTarget: selectBufferingTarget)
                                }
                            )
                            .background {
                                TVVerticalSwipeObserver(isActive: !viewModel.isHoldSeeking) {
                                    viewModel.revealControls()
                                }
                                .frame(width: 1, height: 1)
                            }
                            .ignoresSafeArea()
                        }

                        // Keep a focus target under the player's Play/Pause
                        // and Menu handlers until the controls can take over.
                        // Only a visible buffering prompt takes arrows or Select.
                        if !showsChannelList && viewModel.isStartingPlayback && !viewModel.isHUDPresented {
                            TVPressCaptureView(
                                onArrowTap: { _ = moveBufferingSelectTarget($0) },
                                onSelect: { if showsBufferingPill { selectBufferingTarget() } }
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
                                bufferingPillFocus: $focusedBufferingAction,
                                showsCornerCapsule: showsWatchPartySyncCapsule,
                                channelSession: channelSession,
                                onShowChannels: { opener in
                                    listOpener = opener
                                    showsChannelList = true
                                },
                                channelsPresented: showsChannelList,
                                onChannelsHeld: { isChannelListHeld = $0 },
                                onTimelineScrubbingChange: { isTimelineScrubbing = $0 }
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
                        } else if viewModel.touchesLocked {
                            // Remove the gesture recognizers as well as the buttons.
                            // A glass overlay alone can still let a double tap seek.
                            MobilePlayerTouchLock {
                                viewModel.touchesLocked = false
                                viewModel.revealControls()
                            }
                            .zIndex(2)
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
                                showsRemainingTime: $showsRemainingTime,
                                showsStats: $showsStats,
                                onDismiss: { dismissPlayer() },
                                onLockTouches: {
                                    viewModel.touchesLocked = true
                                    viewModel.dismissControls()
                                }
                            )
                        }
                        #endif

                        subtitleSyncIndicator
                            #if os(iOS)
                            .allowsHitTesting(!viewModel.touchesLocked)
                            .accessibilityHidden(viewModel.touchesLocked)
                            #endif
                    }

                    // Outside the playback-only branch, so an end that stopped
                    // short explains itself on the end-of-playback screen too,
                    // above that screen's video preview. The buffering pill
                    // shares the notice stack, in its top-trailing corner and
                    // below any notice.
                    #if os(tvOS)
                    // Below PlayerNoticeStack so buffering recovery prompts and
                    // identity notices remain visible during slow remote starts.
                    remotePlaybackTransitionOverlay
                    #endif
                    if remoteStart != nil {
                        SiloRemoteLaunchOverlay(start: remoteStart, title: viewModel.title,
                                                incoming: SiloRemoteDevices.shared.joining)
                    }
                    #if os(tvOS)
                    // Keep the pill below Info while it is open.
                    // Below the clock while the controls are up.
                    PlayerNoticeStack(pillMinY: viewModel.showControls ? 120 : SiloTheme.safePadding) {
                        if let identity = remoteIdentityNotice {
                            RemotePlaybackIdentityNotice(identity: identity)
                                .transition(.opacity)
                        } else if let notice = viewModel.presentedNotice {
                            PlayerNoticeOverlay(notice: notice)
                        }
                        tvBufferingPill
                    }
                    // Slides in, and out when its timer runs out; an answer
                    // takes it down at once (see `selectBufferingPrimary`).
                    .animation(.easeOut(duration: 0.2), value: viewModel.showBufferingPill)
                    .animation(.easeOut(duration: SiloTheme.fastDuration), value: viewModel.isHUDPresented)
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
                    .allowsHitTesting(!viewModel.touchesLocked)
                    .accessibilityHidden(viewModel.touchesLocked)
                    #endif
                    #if os(iOS)
                    // Above the notice, which starts at the same corner.
                    if viewModel.showNextUpScreen { loadingCloseButton }
                    #endif

                    if !showsChannelCard { loadingSpinner }
                    if watchPartyContext != nil, let activity = WatchPartySession.shared.activity {
                        WatchPartyActivityView(activity: activity)
                    }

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
            #if os(tvOS)
            .opacity(showsChannelList ? 0 : 1)
            #endif
        }
        .playerLoadingSpinnerVisibility(isActive: isLoadingSpinnerActive, isVisible: $showsLoadingSpinner)
        #if os(iOS)
        .onPreferenceChange(MobileSpinnerPlacement.self) { spinnerPlacement = $0 }
        .onPreferenceChange(MobilePlayerBottomInsetKey.self) { mobileBottomInset = $0 }
        .onChange(of: viewModel.showNextUpScreen || viewModel.hasReachedEndOfFile
            || viewModel.error != nil || viewModel.isStartingPlayback || partyCountdown != nil
        ) { _, interrupted in
            if interrupted { viewModel.touchesLocked = false }
        }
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
                    && !viewModel.showNextUpScreen && !viewModel.touchesLocked
            )
        )
        #endif
        #if os(tvOS)
        // Physical Play/Pause on the Siri remote always toggles playback
        // and brings the transport bar back.
        .onPlayPauseCommand {
            if let countdown = partyCountdown {
                WatchPartySession.shared.advance(countdown, playNow: true)
            } else if viewModel.showNextUpScreen {
                viewModel.playNextEpisodeNow()
            } else {
                playPause()
            }
        }
        // Menu button: step seek-session → HUD → buffering pill → (starting:
        // dismiss) → timed skip pill → overlay → dismiss.
        // Matches the Infuse / Apple TV pattern. Runs at the shell level
        // so it fires even if focus has drifted — the HUD's own
        // `onExitCommand` handles the common case where focus is inside
        // it; this fallback keeps the user from getting stuck.
        .onExitCommand {
            if showsChannelList {
                showsChannelList = false
            } else if let countdown = partyCountdown, WatchPartySession.shared.room?.selfCanManageRoom == true,
               WatchPartySession.shared.room?.upNext != nil {
                WatchPartySession.shared.advance(countdown, playNow: false)
            } else if partyCountdown != nil {
                dismissPlayer()
            } else if viewModel.showNextUpScreen {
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
            } else if viewModel.showControls {
                // Also while paused: the first Menu only closes the controls.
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
        .modifier(RemotePlayerObserver(viewModel: viewModel))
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
        #if os(tvOS)
        .modifier(LiveTVChannelsLayout(
            store: .shared, channelID: channelSession?.channelId, presented: $showsChannelList,
            isHeld: isChannelListHeld, opener: listOpener,
            select: { channelSession?.select($0) }
        ))
        // Back in front, or awake again: ask what the channel shows now. The
        // player and its position stay while it is still the same program.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            channelSession?.verify()
        }
        // The live point and the slot's end are counted on this device's
        // clock. When the clock is set, a new tune measures them again.
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            channelSession?.verify()
        }
        #endif
        .onAppear(perform: playerAppeared)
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
            latePause?.cancel()
            timelinePreviewHideTask?.cancel()
            timelinePreviewHideTask = nil
            #endif
            guard ownsPlayer else { return }
            #if os(iOS)
            viewModel.playerPresentationDidDisappear()
            #else
            viewModel.cleanup()
            #endif
            #if os(tvOS)
            TVControlReceiver.shared.unregisterPlayer(viewModel)
            #endif
            #if os(iOS)
            orientationCoordinator.deactivatePlayer(owner: viewModel)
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

    /// False for a channel, whose player outlives this screen.
    private var ownsPlayer: Bool {
        #if os(tvOS)
        scheduled == nil
        #else
        true
        #endif
    }

    private func playerAppeared() {
        guard ownsPlayer else { return }
        if let context = watchPartyContext {
            #if os(iOS)
            AirPlayPlayback.shared.stop()
            orientationCoordinator.activatePlayer(owner: viewModel)
            viewModel.playerPresentationDidAppear()
            #endif
            let adapter = WatchPartyPlaybackAdapter(player: viewModel)
            WatchPartySession.shared.bind(adapter, context: context)
            #if DEBUG && (os(iOS) || os(tvOS))
            AgentAutomation.shared.player = viewModel
            #endif
            #if os(tvOS)
            TVControlReceiver.shared.registerPlayer(viewModel, contentId: contentId)
            #endif
            return
        }
        #if os(iOS)
        // A Picture in Picture restore, or the bar of a title on an AirPlay TV,
        // re-presents this cover for a session that is still playing. Adopt that view model instead of minting a
        // new one, and skip the load — the session never stopped.
        if let restored = PlayerPresentationRestoration.consumeAdoption(matching: contentId) {
            viewModel = restored
            AirPlayPlayback.shared.letGo(of: restored)
            orientationCoordinator.activatePlayer(owner: restored)
            restored.playerPresentationDidAppear()
            SiloRemoteDevices.shared.attach(restored, start: nil)
            bindPictureInPicture(to: restored)
            return
        }
        AirPlayPlayback.shared.stop()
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
        orientationCoordinator.activatePlayer(owner: activeViewModel)
        activeViewModel.playerPresentationDidAppear()
        bindPictureInPicture(to: activeViewModel)
        #endif
        SiloRemoteDevices.shared.attach(activeViewModel, start: remoteStart)
        startPlayback(on: activeViewModel)
        #if os(tvOS)
        TVControlReceiver.shared.registerPlayer(activeViewModel, contentId: contentId)
        withAnimation(.easeInOut(duration: 0.2)) {
            remoteIdentityNotice = RemotePlaybackIdentityManager.shared.activeIdentity
        }
        #endif
    }

    private func startPlayback(on activeViewModel: PlayerViewModel) {
        #if os(tvOS)
        if let detailPlayback {
            activeViewModel.loadAndPlay(from: detailPlayback)
            return
        }
        #endif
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
            artworkURLHint: NowPlayingController.preferredArtworkURL(poster: posterURLHint, backdrop: backdropURLHint),
            shuffle: shuffle,
            remoteStart: remoteStart
        )
    }

    private var partyCountdown: WatchPartyUpNext? {
        guard let watchPartyContext, watchPartyContext == WatchPartySession.shared.playbackContext else { return nil }
        return WatchPartySession.shared.countdown
    }

    #if os(tvOS)
    private func showFullGuide() {
        guard let channelSession else { return }
        LiveTVStore.shared.requestFullGuide(channelID: channelSession.channelId)
    }
    #endif

    private func dismissPlayer() {
        if watchPartyContext != nil, WatchPartySession.shared.isEngaged, viewModel.remoteDismissToken == nil {
            showsPartyPanel = true
            return
        }
        #if os(iOS)
        if AirPlayPlayback.shared.keep(viewModel) {
            closePresentation()
            return
        }
        #endif
        if ownsPlayer { viewModel.cleanup() }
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
        timelinePreviewFade = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            if !isTimelinePreviewVisible {
                isTimelinePreviewVisible = true
            }
        }
    }

    /// Left and Right over the picture. Only the timeline shows, and a channel
    /// stops at live.
    private func skipOverPicture(forward: Bool) {
        let isChannel = channelSession != nil
        if isChannel, forward, !liveChannelCanSkipForward(viewModel) {
            viewModel.showTimelineNote(.tvPlayerLive)
        } else if isChannel, !forward, viewModel.timelinePosition < 1 {
            viewModel.showTimelineNote(.tvPlayerRewindUnavailable)
        } else if forward {
            viewModel.skipForward(revealingControls: false)
        } else {
            viewModel.skipBackward(revealingControls: false)
        }
        timelinePreviewHideTask?.cancel()
        timelinePreviewFade = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) { isTimelinePreviewVisible = true }
        skippedTimelineEnds = .now.advanced(by: .seconds(TVPlayerMetrics.skippedTimelineStays))
        scheduleTimelinePreviewHide()
    }

    /// Pauses at once. On a channel a second press right after goes to the last
    /// one, which plays: the pause belongs to the channel left behind.
    private func playPause() {
        guard let channelSession, !showsChannelCard, !showsChannelList, !viewModel.isHUDPresented,
              !viewModel.isHoldSeeking, !isTimelineScrubbing,
              let previous = LiveTVStore.shared.stream.previousChannel else {
            doublePlayPause.forget()
            return togglePlayPause()
        }
        if doublePlayPause.press() {
            channelSession.select(previous)
        } else {
            togglePlayPause()
        }
    }

    /// Over Dolby Vision the controls go on screen before the picture stops:
    /// they came late when both happened at once.
    private func togglePlayPause() {
        latePause?.cancel()
        guard viewModel.activeDynamicRange == .dolbyVision, channelSession == nil, !WatchPartySession.shared.isEngaged,
              viewModel.offersPause, !viewModel.showControls, !viewModel.isStartingPlayback, !viewModel.isHoldSeeking,
              !showsChannelCard else {
            if !viewModel.showControls { TVControlsTiming.shared.pressed("pause") }
            return viewModel.togglePlayPause()
        }
        TVControlsTiming.shared.pressed("pause")
        viewModel.revealControls()
        let model = viewModel
        let content = model.currentRemoteContentId, commands = model.viewerTransportCommandCount
        latePause = Task { @MainActor in
            await TVFrames.pass(2)
            // Another press, another film or a command from a phone can have
            // come in between.
            if !Task.isCancelled, model.currentRemoteContentId == content, model.viewerTransportCommandCount == commands,
               model.offersPause { model.togglePlayPause() }
        }
    }

    private func scheduleTimelinePreviewHide(after seconds: Double = TVPlayerMetrics.skippedTimelineStays) {
        guard isTimelinePreviewVisible else { return }
        timelinePreviewHideTask?.cancel()
        // The finger that clicked leaves the remote right after. The skip's
        // own time goes on.
        let end = max(ContinuousClock.now.advanced(by: .seconds(seconds)), skippedTimelineEnds ?? .now)
        timelinePreviewHideTask = Task { @MainActor in
            try? await Task.sleep(until: end, clock: .continuous)
            guard !Task.isCancelled else { return }
            hideTimelinePreview()
        }
    }

    private func hideTimelinePreview(immediately: Bool = false) {
        timelinePreviewHideTask?.cancel()
        timelinePreviewHideTask = nil
        if immediately {
            timelinePreviewFade = nil
            isTimelinePreviewVisible = false
            return
        }
        guard isTimelinePreviewVisible else { return }
        let token = UUID()
        timelinePreviewFade = token
        withAnimation(.easeOut(duration: SiloTheme.fastDuration), completionCriteria: .removed) {
            isTimelinePreviewVisible = false
        } completion: {
            if timelinePreviewFade == token { timelinePreviewFade = nil }
        }
    }
    #endif

    #if os(tvOS)
    /// The preview, or what is still fading of it.
    private var isTimelinePreviewOnScreen: Bool { isTimelinePreviewVisible || timelinePreviewFade != nil }

    /// Nothing stands in the picture's corners, where a channel's logo goes.
    /// The channel list cuts off the picture's sides, corners included.
    private var isPictureClear: Bool {
        !showsChannelList && !isTimelinePreviewOnScreen && !viewModel.isHoldSeeking && !viewModel.isHUDPresented
            && !viewModel.showControls && viewModel.channelControlsFade == nil
    }
    #endif

    /// Video surface. tvOS uses focus-driven transport; on iOS the touch
    /// gestures (tap-to-toggle, pinch, double-tap skip, …) live in
    /// `MobilePlayerGestureLayer`, mounted above this surface.
    ///
    /// Aether owns native/software route selection behind this one surface.
    private func playerSurface() -> some View {
        #if os(tvOS)
        PlayerVideoSurface(
            viewModel: viewModel, showsPlayerControls: !showsChannelList,
            showsTimelinePreview: isTimelinePreviewOnScreen, isClearForLogo: isPictureClear
        )
        #else
        PlayerVideoSurface(viewModel: viewModel, bottomObstruction: mobileBottomInset)
        #endif
    }

    #if os(tvOS)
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

    #if os(tvOS)
    /// Active remote start/switch overlay when a phone is starting or switching
    /// playback on this TV. Renders immediately (bypassing the 500ms stall
    /// spinner delay) and dissolves as soon as the first frame renders.
    private var activeRemoteTransition: TVRemotePlaybackTransition? {
        guard viewModel.error == nil,
              !viewModel.showNextUpScreen,
              let transition = controlReceiver.remoteTransition else { return nil }
        if transition.contentId == nil { return transition }
        if transition.contentId != viewModel.currentRemoteContentId { return transition }
        return viewModel.isAwaitingFirstFrame ? transition : nil
    }

    private var remotePlaybackTransitionOverlay: some View {
        ZStack {
            if let transition = activeRemoteTransition {
                let verifiedIncomingTitle: String? = {
                    guard let targetId = transition.contentId,
                          targetId == viewModel.currentRemoteContentId else {
                        return nil
                    }
                    return viewModel.title
                }()
                TVRemotePlaybackTransitionOverlay(
                    transition: transition,
                    verifiedIncomingTitle: verifiedIncomingTitle
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: activeRemoteTransition != nil)
        .allowsHitTesting(false)
    }
    #endif

    // MARK: - Loading spinner

    private var showsChannelCard: Bool {
        #if os(tvOS)
        guard let channelSession else { return false }
        return channelSession.phase.displayed(showsPicture: viewModel.showsChannelPicture) != .playing
        #else
        return false
        #endif
    }

    /// The channel has no picture: its card takes the screen, with the
    /// channel controls.
    @ViewBuilder
    private var channelCard: some View {
        #if os(tvOS)
        if let channelSession,
           channelSession.phase.displayed(showsPicture: viewModel.showsChannelPicture) == .tuning {
            TVChannelTuningView(store: .shared, isListOpen: showsChannelList, onHeld: { isChannelListHeld = $0 }) {
                listOpener = .hold
                showsChannelList = true
            }
        } else if let channelSession {
            LiveChannelCard(
                session: channelSession,
                onGuide: showFullGuide,
                onChannels: {
                    listOpener = .button
                    showsChannelList = true
                },
                channelsPresented: showsChannelList,
                showsPicture: viewModel.showsChannelPicture
            )
        }
        #endif
    }

    /// Over playback only: the Next Up screen shows its own progress. On tvOS
    /// the remote playback transition overlay takes its place while active.
    private var isLoadingSpinnerActive: Bool {
        // A channel's card says what it is waiting for itself.
        if showsChannelCard { return false }
        if let remoteStart, SiloRemoteDevices.shared.joining?.playbackAttemptId == remoteStart.attemptId { return false }
        #if os(tvOS)
        if activeRemoteTransition != nil { return false }
        #endif
        return viewModel.isWaitingToPlay && !viewModel.showNextUpScreen
    }

    /// Centered on the picture: above the fold in the tabletop posture, and
    /// on tvOS below the player menu's panel while it is open.
    private var loadingSpinner: some View {
        ZStack {
            #if os(iOS)
            if showsLoadingSpinner && spinnerPlacement != .playButton {
                GeometryReader { proxy in
                    let height = pictureHeight(in: proxy)
                    let aboveSheet = spinnerPlacement == .aboveSheet && tabletopLayout == nil
                    let drawer = MobilePlayerInspectorLayout.drawerWidth + MobilePlayerInspectorLayout.drawerInset
                    PlayerLoadingSpinner()
                        .frame(maxWidth: .infinity)
                        .frame(height: aboveSheet ? height / 2 : height)
                        .padding(.trailing, spinnerPlacement == .besideDrawer ? drawer : 0)
                }
                .ignoresSafeArea()
                .transition(.opacity)
            }
            #else
            if showsLoadingSpinner {
                PlayerLoadingSpinner()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
            #endif
        }
        #if os(iOS)
        // Moves with the controls' own fade.
        .animation(.easeOut(duration: 0.18), value: spinnerPlacement)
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
    /// Root Select acts on the pill: a press capture is mounted and no seek
    /// session claims Select first.
    private var bufferingPillIsSelectTarget: Bool {
        guard !viewModel.isHUDPresented else { return false }
        if viewModel.isStartingPlayback { return showsBufferingPill }
        return !viewModel.showControls && !viewModel.isHoldSeeking
    }

    /// One focus owner at a time (docs/tvos-focus.md), as for the intro pill.
    /// With the controls hidden, or a load starting, a press capture owns the
    /// remote and routes Select to the pill, so the pill is not focusable. With
    /// the transport up it is ordinary buttons in the native focus graph, and
    /// Down moves on to the scrubber while its timer runs. It also leaves the
    /// graph during a timeline scrub, so a drag that drifts upward cannot land
    /// here and cancel the scrub, and while a player menu owns focus.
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
            // Below the clock while the controls are up.
            SubtitleSyncIndicator(notice: notice)
                .padding(.top, viewModel.showControls ? 160 : 0)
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
            retryChangesASetting: viewModel.errorOffersAutomatic,
            onRetry: { viewModel.retry() },
            onGoBack: { dismissPlayer() }
        )
        // A card whose Retry comes to change a setting while it is on screen
        // is another card: it mounts anew and takes its own first focus, so
        // the button under the viewer's finger is never renamed in place.
        .id(viewModel.errorOffersAutomatic)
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

struct PlayerVideoSurface: View {
    let viewModel: PlayerViewModel
    var showsPlayerControls = false
    var showsTimelinePreview = false
    var bottomObstruction: CGFloat = 0
    /// Whether nothing else is drawn over the picture, where a channel's logo
    /// can stand. Nil for a small picture, which shows none.
    var isClearForLogo: Bool?

    var body: some View {
        AetherPlayerSurface(engine: viewModel.aetherEngine)
            .background(Color.black)
            .overlay {
                if let isClearForLogo { LiveChannelLogo(viewModel: viewModel, isClear: isClearForLogo) }
            }
            .overlay {
                PlayerSubtitleLayer(
                    viewModel: viewModel, showsPlayerControls: showsPlayerControls,
                    showsTimelinePreview: showsTimelinePreview, bottomObstruction: bottomObstruction
                )
            }
    }
}

#if os(tvOS)
/// Waits for the screen itself: a frame lasts 17 ms at 60 Hz and 42 at 24.
@MainActor
private final class TVFrames: NSObject {
    private var left: Int
    private var done: CheckedContinuation<Void, Never>?

    private init(_ count: Int) { left = count }

    static func pass(_ count: Int) async {
        let frames = TVFrames(count)
        await withCheckedContinuation { done in
            frames.done = done
            CADisplayLink(target: frames, selector: #selector(tick)).add(to: .main, forMode: .common)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        left -= 1
        guard left <= 0 else { return }
        link.invalidate()
        done?.resume()
        done = nil
    }
}
#endif

/// Subtitle overlay. It reads the playback clock, so clock ticks re-render
/// this layer rather than the player shell.
private struct PlayerSubtitleLayer: View {
    let viewModel: PlayerViewModel
    let showsPlayerControls: Bool
    let showsTimelinePreview: Bool
    let bottomObstruction: CGFloat

    private var channelSubtitleClearance: CGFloat {
        #if os(tvOS)
        showsPlayerControls ? viewModel.tvSubtitleClearance(showsTimelinePreview: showsTimelinePreview) : 0
        #else
        bottomObstruction
        #endif
    }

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
            subtitleSyncMs: viewModel.settings.subtitleSyncMs,
            brightnessPercent: viewModel.activeSubtitleBrightness,
            bottomObstruction: channelSubtitleClearance
        )
    }
}

/// Tells the other devices what this player does. Whatever holds the player
/// mounts it.
struct RemotePlayerObserver: ViewModifier {
    let viewModel: PlayerViewModel

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.remoteSessionReady) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
            .onChange(of: viewModel.currentRemoteSessionId) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
            .onChange(of: viewModel.isPlaying) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
            .onChange(of: viewModel.selectedAudioId) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
            .onChange(of: viewModel.selectedSubtitleId) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
            .onChange(of: viewModel.error != nil) { _, _ in SiloRemoteDevices.shared.playerChanged(viewModel) }
    }
}
