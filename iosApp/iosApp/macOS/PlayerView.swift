import AetherEngine
import AppKit
import SwiftUI

struct PlayerView: View {
    private let request: MacPlayerRequest
    private let libraryId: Int?

    /// Created once on appear. A `State` initial value would build, and then
    /// discard, a full playback engine (with its audio-session claim) on
    /// every init of this view.
    @State private var viewModel: PlayerViewModel?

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
        watchPartyContext: WatchPartyPlaybackContext? = nil,
        onCloseParty: (() -> Void)? = nil
    ) {
        self.libraryId = libraryId
        request = MacPlayerRequest(
            contentId: contentId,
            preferredFileId: preferredFileId,
            pinsVersion: pinsVersion,
            preferredAudioTrackIndex: preferredAudioTrackIndex,
            preferredSubtitleTrackIndex: preferredSubtitleTrackIndex,
            startFromBeginning: startFromBeginning,
            resumePositionOverride: resumePositionOverride,
            prefersLastUsedVersion: prefersLastUsedVersion,
            offlineDownloadId: offlineDownloadId,
            watchPartyContext: watchPartyContext,
            onCloseParty: onCloseParty
        )
    }

    var body: some View {
        if let viewModel {
            MacPlayerScreen(request: request, viewModel: viewModel)
        } else {
            Color.black
                .ignoresSafeArea()
                .onAppear { viewModel = PlayerViewModel(libraryId: libraryId) }
        }
    }
}

/// The player showing a TV channel: one scheduled program after another,
/// with the channel's own controls.
struct LiveChannelPlayerView: View {
    let channelID: String

    @State private var viewModel: PlayerViewModel?

    var body: some View {
        if let viewModel {
            // A view model that was cleaned up cannot play again. When this
            // view comes back with one, the screen is rebuilt on a new one.
            MacPlayerScreen(
                request: nil, channelID: channelID, viewModel: viewModel,
                onNeedsNewViewModel: { self.viewModel = PlayerViewModel() }
            )
            .id(ObjectIdentifier(viewModel))
        } else {
            Color.black
                .ignoresSafeArea()
                .onAppear { viewModel = PlayerViewModel() }
        }
    }
}

private struct MacPlayerRequest {
    let contentId: String
    let preferredFileId: Int?
    /// The viewer picked `preferredFileId` in a version picker.
    let pinsVersion: Bool
    let preferredAudioTrackIndex: Int?
    let preferredSubtitleTrackIndex: Int?
    let startFromBeginning: Bool
    let resumePositionOverride: Double?
    /// Continue Watching resume intent: select the server's last-used file
    /// before the profile-wide quality preference.
    let prefersLastUsedVersion: Bool
    /// Set when the caller wants offline playback of a completed download.
    /// Routes the prepare through `OfflinePlaybackBuilder` (stored manifest
    /// + local media file, no server session) so playback works with no
    /// network.
    let offlineDownloadId: String?
    let watchPartyContext: WatchPartyPlaybackContext?
    let onCloseParty: (() -> Void)?
}

private struct MacPlayerScreen: View {
    /// The library title to play; nil when the player shows a channel.
    let request: MacPlayerRequest?
    var channelID: String? = nil
    let viewModel: PlayerViewModel
    /// Asks the owner for a new view model in place of a disposed one.
    var onNeedsNewViewModel: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    /// Keeps the player on its channel while it shows one.
    @State private var channelSession: LiveChannelSession?
    @State private var showsChannelList = false
    /// A HUD control has keyboard focus (keyboard navigation).
    @FocusedValue(\.macPlayerHUDHasFocus) private var hudHasFocus
    /// The control-bar popover that is open, if any.
    @State private var openPanel: MacPlayerPanel?
    /// True while a native macOS HUD menu (Chapters, Quality, Speed) is open
    /// and tracking pointer/keyboard input, pinning the HUD visible underneath.
    @State private var isTrackingMenu = false
    @State private var showsParty = false
    /// How far up from the bottom edge the control bar reaches.
    @State private var controlBarHeight: CGFloat = 0
    /// The loading spinner is up, on its show delay and minimum time.
    @State private var showsLoadingSpinner = false
    /// The window is in, or entering, full screen.
    @State private var isFullScreen = false
    @State private var titleBarHeight: CGFloat = 0
    /// The pointer is over the player.
    @State private var isPointerOver = false
    /// Last pointer position on screen. Hiding the title bar shifts the
    /// player, which re-reports the pointer at a new local point; comparing
    /// screen positions keeps that from counting as a move and bringing the
    /// controls straight back.
    @State private var lastPointerLocation: CGPoint?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let error = viewModel.error {
                errorView(error)
                if request?.watchPartyContext != nil {
                    Button(.watchPartyTitle) { showsParty = true }
                        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            } else if let channelSession, channelSession.phase != .playing {
                // The channel has no picture: its card takes the window, with
                // the channel controls.
                LiveChannelCard(
                    session: channelSession,
                    onGuide: {
                        LiveTVStore.shared.requestFullGuide(channelID: channelSession.channelId)
                        dismiss()
                    },
                    onChannels: { showsChannelList = true }
                )
                // The card has only native controls. Let Full Keyboard Access
                // deliver Space and Return to its focused button.
                MacPlayerKeyMonitor(isEnabled: !showsChannelList, controlHasFocus: true) { command in
                    handleCommand(command)
                }
                .frame(width: 0, height: 0)
            } else {
                playerSurface

                // Clicks on the picture land here; the controls above it take
                // their own. A click brings the controls up, a double click
                // toggles full screen.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture(count: 2) { toggleFullScreen() }
                    .simultaneousGesture(TapGesture().onEnded { viewModel.revealControls() })

                if shouldShowControls {
                    MacPlayerScrims()
                        .transition(.opacity)

                    MacPlayerControls(
                        viewModel: viewModel,
                        isFullScreen: isFullScreen,
                        openPanel: $openPanel,
                        onToggleFullScreen: toggleFullScreen,
                        onHeightChange: { controlBarHeight = $0 },
                        channelSession: channelSession,
                        onShowChannels: { showsChannelList = true }
                    )
                    .transition(.opacity)
                }

                if let pill = viewModel.introSkipPrompt.pill ?? viewModel.segmentSkipPill {
                    // The untimed pill stays hidden while the timeline is
                    // dragged, where it would sit over the scrub preview.
                    let hidesForScrub = !pill.isTimed && viewModel.showsScrubPreview
                    MacIntroSkipPill(pill: pill) {
                        if viewModel.showSegmentSkip { viewModel.skipCurrentSegment() }
                        else { viewModel.activateIntroSkipPrompt() }
                    }
                    .padding(.trailing, 32)
                    // Above the controls while they show; toward the corner
                    // once they hide.
                    .padding(.bottom, shouldShowControls ? controlBarHeight + 16 : 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .opacity(hidesForScrub ? 0 : 1)
                    .accessibilityHidden(hidesForScrub)
                    .transition(.opacity)
                }

                if viewModel.showNextUpScreen {
                    MacNextUpCard(viewModel: viewModel, onClose: closePlayer)
                        .frame(maxWidth: 520)
                        .padding(.trailing, 32)
                        // Above the controls while they show.
                        .padding(.bottom, shouldShowControls ? controlBarHeight + 16 : 32)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if showsLoadingSpinner {
                    PlayerLoadingSpinner()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)
                }

                // The notice position, below the window's title bar. The
                // buffering pill shares it, below any notice.
                PlayerNoticeStack {
                    if let notice = viewModel.presentedNotice {
                        PlayerNoticeOverlay(notice: notice)
                    }
                    if let pill = viewModel.bufferingPill {
                        MacBufferingQualityPill(
                            pill: pill,
                            onPrimary: { viewModel.selectBufferingPrimary() },
                            onSecondary: { viewModel.selectBufferingKeep() }
                        )
                        .padding(.horizontal, SiloTheme.safePadding)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .playerNoticeStackPill()
                    }
                }
                .besideSubtitleMoveBar(viewModel.subtitleMove)
                .padding(.top, 72)

                if let notice = viewModel.subtitleSync.notice {
                    SubtitleSyncIndicator(notice: notice) {
                        viewModel.subtitleSync.dismissNotice()
                    }
                    .padding(.top, 24)
                    .padding(.trailing, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.opacity)
                }

                if request?.watchPartyContext != nil {
                    if let countdown = WatchPartySession.shared.countdown {
                        WatchPartyCountdownView(session: .shared, transition: countdown)
                    } else {
                        if shouldShowControls {
                            Button(.watchPartyTitle, systemImage: "person.3") { showsParty = true }
                                .buttonStyle(.bordered)
                                .padding(28)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        }
                        if let activity = WatchPartySession.shared.activity {
                            WatchPartyActivityView(activity: activity)
                        }
                    }
                }

                if let move = viewModel.subtitleMove {
                    SubtitleMoveOverlay(viewModel: viewModel, session: move)
                }

                MacPlayerKeyMonitor(isEnabled: viewModel.subtitleMove == nil && openPanel == nil && !isTrackingMenu && !showsParty && !showsChannelList, controlHasFocus: hudHasFocus == true) { command in
                    handleCommand(command)
                }
                .frame(width: 0, height: 0)
            }
        }
        .background {
            // The picture runs under the title bar, so swipes there count too.
            MacPlayerTrackpadScrubCapture(
                viewModel: viewModel,
                isEnabled: viewModel.error == nil && !viewModel.isStartingPlayback && openPanel == nil && !isTrackingMenu && !showsChannelList
                    && viewModel.subtitleMove == nil
            )
            .ignoresSafeArea()
        }
        .modifier(SubtitleMoveSupervision(
            viewModel: viewModel,
            isInterrupted: showsChannelList || showsParty
                || (request?.watchPartyContext != nil && WatchPartySession.shared.countdown != nil)
        ))
        .playerLoadingSpinnerVisibility(isActive: viewModel.isWaitingToPlay, isVisible: $showsLoadingSpinner)
        // Every mouse move brings the controls up; `onHover` only reports
        // the pointer entering the window.
        .onContinuousHover { phase in
            switch phase {
            case .active:
                let location = NSEvent.mouseLocation
                isPointerOver = true
                guard location != lastPointerLocation else { return }
                lastPointerLocation = location
                viewModel.revealControls()
            case .ended:
                // Keep the last position: hiding the title bar ends and
                // restarts the hover without the pointer moving.
                isPointerOver = false
            }
        }
        .onChange(of: shouldShowControls) { _, showing in
            // The pointer goes with the controls and comes back on the next move.
            if !showing, isPointerOver, !showsChannelList {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        .onChange(of: viewModel.isStartingPlayback) { _, isStarting in
            // Read the subtitles' sync state once playback is up, so the
            // first look at the subtitles menu already shows it.
            if !isStarting { viewModel.refreshSubtitleSync() }
        }
        .onChange(of: openPanel) { _, panel in
            // The bar stays for the usual time after a popover closes.
            if panel == nil { viewModel.revealControls() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            guard shouldShowControls || isPointerOver else { return }
            isTrackingMenu = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in
            guard isTrackingMenu else { return }
            isTrackingMenu = false
            viewModel.revealControls()
        }
        .onChange(of: viewModel.remoteDismissToken) { _, newValue in
            guard newValue != nil else { return }
            closePlayer()
        }
        .sheet(isPresented: $showsParty) {
            WatchPartyRoomPanel(session: .shared, playbackEnded: viewModel.hasReachedEndOfFile)
                .frame(minWidth: 640, minHeight: 520)
        }
        // Keep the channel layout mounted while onAppear opens the session.
        // Only leaving the player should close it and dispose the view model.
        .modifier(LiveTVChannelsLayout(
            store: .shared, channelID: channelSession?.channelId ?? channelID,
            presented: $showsChannelList, select: { channelSession?.select($0) }
        ))
        .onAppear {
            if let channelID {
                guard channelSession == nil else { return }
                if viewModel.needsReplacementForPresentation, let onNeedsNewViewModel {
                    onNeedsNewViewModel()
                    return
                }
                channelSession = LiveChannelSession.open(channelID, in: viewModel, store: .shared)
            } else if let request {
                if let context = request.watchPartyContext {
                    WatchPartySession.shared.bind(WatchPartyPlaybackAdapter(player: viewModel), context: context)
                    return
                }
                viewModel.loadAndPlay(
                    contentId: request.contentId,
                    preferredFileId: request.preferredFileId,
                    pinsVersion: request.pinsVersion,
                    preferredAudioTrackIndex: request.preferredAudioTrackIndex,
                    preferredSubtitleTrackIndex: request.preferredSubtitleTrackIndex,
                    startFromBeginning: request.startFromBeginning,
                    resumePositionOverride: request.resumePositionOverride,
                    prefersLastUsedVersion: request.prefersLastUsedVersion,
                    offlineDownloadId: request.offlineDownloadId
                )
            }
        }
        .onDisappear {
            channelSession?.close()
            channelSession = nil
            viewModel.cleanup()
        }
        .onChange(of: showsChannelList) { _, visible in
            if !visible { viewModel.revealControls() }
        }
        // Back in front, or awake again: ask what the channel shows now. The
        // player and its position stay while it is still the same program.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            channelSession?.verify()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            channelSession?.verify()
        }
        // The live point and the slot's end are counted on this Mac's clock.
        // When the clock is set, a new tune measures them again.
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in
            channelSession?.verify()
        }
        // Pills and notices wait while this window can't be seen.
        .background(MacWindowVisibilityReader { viewModel.playerWindowVisibilityChanged($0) })
        // The intro pill that timed out returns while the controls show.
        .onChange(of: shouldShowControls, initial: true) { _, visible in
            viewModel.playerControlsVisibilityChanged(visible)
        }
        // In full screen the title bar comes and goes with the controls, so
        // the picture has the screen to itself while they're hidden.
        .background(MacPlayerFullScreenBridge(hidesToolbar: !shouldShowControls) { isFullScreen = $0 })
        .preferredColorScheme(.dark)
        // What is playing shows in the HUD, as on web; the title bar keeps
        // only the back button. The title still names the window in the
        // Window menu and Mission Control.
        .navigationTitle(viewModel.title.isEmpty ? "Silo" : viewModel.title) // i18n-ignore: app name
        .toolbar(removing: .title)
        .animation(.easeOut(duration: 0.16), value: shouldShowControls)
        .animation(.easeOut(duration: 0.2), value: viewModel.showIntroSkip)
        .animation(.easeOut(duration: 0.2), value: viewModel.showBufferingPill)
        .animation(.easeOut(duration: 0.25), value: viewModel.showNextUpScreen)
    }

    /// The controls come in at the first frame; a later stall leaves them as
    /// they are.
    private var shouldShowControls: Bool {
        guard !showsChannelList, !viewModel.isStartingPlayback, viewModel.subtitleMove == nil else { return false }
        return viewModel.showControls || !viewModel.offersPause || openPanel != nil || isTrackingMenu
    }

    /// The title bar belongs to the window, so no text goes under it.
    private var titleBarInsets: SubtitleInsets {
        let height = isFullScreen ? 0 : titleBarHeight
        return SubtitleInsets(safe: EdgeInsets(top: height, leading: 0, bottom: 0, trailing: 0), top: height)
    }

    private var playerSurface: some View {
        ZStack {
            AetherPlayerSurface(engine: viewModel.aetherEngine)
            LiveChannelLogo(viewModel: viewModel, isClear: !shouldShowControls)
            // Subtitles rise above the control bar while it shows.
            MacSubtitleLayer(viewModel: viewModel, bottomObstruction: shouldShowControls ? controlBarHeight : 0)
                .environment(\.subtitleInsets, titleBarInsets)
        }
        // Keep the leading inset: ignoring it centred the picture on the
        // whole window, so part of it sat behind the sidebar and the
        // letterboxing landed on one side only.
        .ignoresSafeArea(edges: .vertical)
        .background {
            // The bar hides with the controls. Text keeps clear of it either
            // way, so it does not move when they come and go.
            GeometryReader { Color.clear.preference(key: MacTitleBarHeightKey.self, value: $0.safeAreaInsets.top) }
        }
        .onPreferenceChange(MacTitleBarHeightKey.self) { height in
            if !isFullScreen { titleBarHeight = max(titleBarHeight, height) }
        }
    }

    private func closePlayer() {
        if let onCloseParty = request?.onCloseParty { onCloseParty() }
        else { dismiss() }
    }

    private func handleCommand(_ command: MacPlayerCommand) {
        if request?.watchPartyContext != nil, let countdown = WatchPartySession.shared.countdown {
            switch command {
            case .escape: showsParty = true
            case .playPause, .confirm: WatchPartySession.shared.advance(countdown, playNow: true)
            default: break
            }
            return
        }
        switch command {
        case .channelUp:
            channelSession?.channelUp()
        case .channelDown:
            channelSession?.channelDown()
        case .playPause:
            viewModel.togglePlayPause()
        case .skipBackward:
            viewModel.skipBackward()
        case .skipForward:
            viewModel.skipForward()
        case .previousChapter:
            viewModel.seekToAdjacentChapter(forward: false)
        case .nextChapter:
            viewModel.seekToAdjacentChapter(forward: true)
        case .cycleAudio:
            viewModel.cycleAudioTrack()
        case .cycleSubtitle:
            viewModel.cycleSubtitleTrack()
        case .toggleSubtitle:
            viewModel.toggleSubtitles()
        case .trackMenu:
            guard viewModel.hasTrackSelectionOptions || viewModel.subtitleSearchEnabled else { return }
            viewModel.revealControls()
            openPanel = .tracks
        case .playbackInfo:
            viewModel.revealControls()
            openPanel = openPanel == .playbackInfo ? nil : .playbackInfo
        case .toggleFullScreen:
            toggleFullScreen()
        case .escape:
            if openPanel != nil {
                openPanel = nil
            } else if viewModel.dismissBufferingPill() {
                // Back on the buffering pill, before the window takes Escape;
                // the next Escape closes the player as usual.
            } else if viewModel.dismissIntroSkipPrompt() || viewModel.dismissSegmentSkipPrompt() {
                // The timed skip pill consumes Escape before the room or window.
            } else if request?.watchPartyContext != nil {
                showsParty = true
            } else if isFullScreen {
                // Leave full screen first, as other Mac players do; the next
                // Escape closes the player.
                toggleFullScreen()
            } else {
                closePlayer()
            }
        case .confirm:
            // Return acts on the timed pill or the Up Next card that is up;
            // with none showing, or only the untimed intro pill that returns
            // with the controls, it does nothing. The controller never shows
            // the two pills together.
            if viewModel.showBufferingPill {
                viewModel.selectBufferingPrimary()
            } else if viewModel.showNextUpScreen {
                // Return plays what Up Next offers, as its Play Now button.
                if viewModel.nextUpEpisode != nil, !viewModel.isNextUpTransitioning {
                    viewModel.playNextEpisodeNow()
                }
            } else if viewModel.segmentSkipPill?.isTimed == true {
                viewModel.skipCurrentSegment()
            } else {
                viewModel.selectIntroSkipPrompt()
            }
        case .speedDown:
            if let slower = viewModel.playbackSpeedChoices.last(where: { $0 < viewModel.effectivePlaybackSpeed }) {
                viewModel.setPlaybackSpeed(slower)
            }
        case .speedUp:
            if let faster = viewModel.playbackSpeedChoices.first(where: { $0 > viewModel.effectivePlaybackSpeed }) {
                viewModel.setPlaybackSpeed(faster)
            }
        case .volumeUp, .volumeDown:
            viewModel.stepVolume(by: command == .volumeUp ? 0.1 : -0.1)
            viewModel.revealControls()
        case .toggleMute:
            viewModel.toggleMuteOrRestore()
            viewModel.revealControls()
        case .normalSpeed:
            viewModel.setPlaybackSpeed(1.0)
        }
    }

    private func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    @ViewBuilder
    private func errorView(_ error: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color.siloError)

            Text(error)
                .font(.siloBody)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)

            HStack(spacing: 12) {
                if viewModel.errorIsRetryable {
                    Button(viewModel.retryButtonTitle) {
                        viewModel.retry()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.siloOnSurface)
                    .foregroundStyle(Color.siloBackground)
                }

                Button(.playerGoBack) {
                    closePlayer()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct MacTitleBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Subtitles read `currentTime`, so they live in their own view: playback
/// ticks then re-render only this layer, not the whole player.
private struct MacSubtitleLayer: View {
    let viewModel: PlayerViewModel
    let bottomObstruction: CGFloat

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
            bottomObstruction: bottomObstruction,
            placement: viewModel.subtitlePlacement,
            isMoving: viewModel.subtitleMove != nil,
            measurement: viewModel.subtitleMove?.measurement ?? viewModel.subtitlePanelMeasurement,
            primaryIsFixed: viewModel.subtitleTrackIsFixed
        )
    }
}
