#if os(iOS)
import Foundation
import SwiftUI

/// Presentation-mode decisions for `SiloControlRemoteView`.
enum SiloControlRemotePresentation {
    /// Covers the whole window on every iPhone Duo pose (folded cover screen
    /// with a side status column, unfolded portrait `regular × regular`, and
    /// unfolded landscape / split detail) so rotating or folding while the
    /// remote is open keeps one continuous presentation instead of dismissing
    /// a sheet and reopening a full-screen cover. Regular iPhone (portrait and
    /// landscape) and iPad remain in a native sheet in every orientation.
    static func coversWindow(
        isPhoneIdiom: Bool,
        presentsDetailFullWindow: Bool,
        hasStatusColumn: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        guard isPhoneIdiom else { return false }
        if presentsDetailFullWindow || hasStatusColumn { return true }
        return horizontalSizeClass == .regular && verticalSizeClass == .regular
    }

    /// Latches the active presentation mode while the remote is on screen so a
    /// transient trait or geometry frame during rotation/folding can never
    /// tear down one presentation to open the other.
    static func effectiveCoversWindow(
        isPresented: Bool,
        liveCoversWindow: Bool,
        latchedCoversWindow: Bool?
    ) -> Bool {
        if isPresented, let latchedCoversWindow {
            return latchedCoversWindow
        }
        return liveCoversWindow
    }
}

extension View {
    /// Shows the TV remote as a sheet, or over the whole window where an
    /// iPhone sheet can't fill it (all iPhone Duo poses). Latches the chosen
    /// presentation style while the remote is open so rotating or folding
    /// rotates the remote in place instead of closing and reopening it.
    func siloRemoteControl(
        isPresented: Binding<Bool>,
        coversWindow: Bool,
        controller: SiloControlClient,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        modifier(SiloRemoteControlPresentationModifier(
            isPresented: isPresented,
            coversWindow: coversWindow,
            controller: controller,
            onDismiss: onDismiss
        ))
    }
}

private struct SiloRemoteControlPresentationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let coversWindow: Bool
    let controller: SiloControlClient
    let onDismiss: (() -> Void)?

    @State private var latchedCoversWindow: Bool?

    private var liveCoversWindow: Bool {
        coversWindow && UIDevice.current.userInterfaceIdiom == .phone
    }

    private var effectiveCoversWindow: Bool {
        SiloControlRemotePresentation.effectiveCoversWindow(
            isPresented: isPresented,
            liveCoversWindow: liveCoversWindow,
            latchedCoversWindow: latchedCoversWindow
        )
    }

    func body(content: Content) -> some View {
        let covers = effectiveCoversWindow
        content
            .onChange(of: isPresented, initial: true) { _, presented in
                if presented {
                    if latchedCoversWindow == nil {
                        latchedCoversWindow = liveCoversWindow
                    }
                } else {
                    latchedCoversWindow = nil
                }
            }
            .sheet(isPresented: Binding(
                get: { isPresented && !covers },
                set: { if $0 || !covers { isPresented = $0 } }
            ), onDismiss: onDismiss) {
                SiloControlRemoteView(controller: controller)
                    .presentationDetents([.large])
            }
            .fullScreenCover(isPresented: Binding(
                get: { isPresented && covers },
                set: { if $0 || covers { isPresented = $0 } }
            ), onDismiss: onDismiss) {
                SiloControlRemoteView(controller: controller)
            }
    }
}

/// Full-screen TV remote: connection states, toolbar, and hardware-volume
/// interception around `RemoteNowPlayingContent`.
struct SiloControlRemoteView: View {
    let controller: SiloControlClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork = SiloControlArtworkResolver()
    @State private var spoilers = EpisodeSpoilerPreferences.shared
    @State private var isShowingPicker = false
    private var devices: SiloRemoteDevices { .shared }
    private func showRooms() { SiloRemotePickerPresenter.present(session: controller.state?.sessionId) }
    @State private var volumeButtons = RemoteHardwareVolumeInterceptor()

    /// The library title whose artwork shows. A channel has its own, by channel.
    private var displayedContentId: String? {
        if let pending = controller.pendingLaunch { return pending.contentId }
        return controller.state.flatMap { $0.channel == nil ? $0.contentId : nil }
    }

    private var isOnChannel: Bool {
        if let pending = controller.pendingLaunch { return pending.channel != nil }
        return controller.state?.channel != nil
    }

    private var isTransitioningPlayback: Bool {
        if controller.pendingLaunch != nil { return true }
        guard let state = controller.state else { return false }
        return state.isStarting
    }

    private var artworkMatchesDisplayedContent: Bool {
        guard let displayedContentId, !displayedContentId.isEmpty else { return false }
        return artwork.artworkContentId == displayedContentId
    }

    private var remoteArtworkSelection: SiloControlRemoteArtworkSelection {
        if isOnChannel { return controller.channelInfo.artwork }
        return SiloControlRemoteArtworkSelection.resolve(
            pending: controller.pendingLaunch,
            resolvedPoster: artwork.posterSlot,
            resolvedBackdrop: artwork.backdropSlot,
            resolvedTilePoster: artwork.tilePosterSlot,
            resolvedAspectRatio: artwork.posterAspectRatio,
            resolvedMatchesContent: artworkMatchesDisplayedContent
        )
    }

    private var backgroundArtworkSlot: SiloControlArtworkSlot? {
        remoteArtworkSelection.background
    }

    private var foregroundPosterSlot: SiloControlArtworkSlot? {
        remoteArtworkSelection.foreground
    }

    private var foregroundPosterAspectRatio: CGFloat {
        CGFloat(remoteArtworkSelection.foregroundAspectRatio)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                HiddenVolumeHost(interceptor: volumeButtons)
                    .frame(width: 1, height: 1)
                    .opacity(0.0001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                SiloControlArtworkBackground(
                    urlString: backgroundArtworkSlot?.url,
                    hidesSpoiler: backgroundArtworkSlot?.hidesSpoiler(with: spoilers.settings) == true,
                    isTransitioning: isTransitioningPlayback
                )
                content
            }
            // The full-window remote accepts a downward pull or sideways swipe.
            // Sheets support swiping sideways away from the scrubber and volume controls.
            .detailSwipeBack(.remote) {
                controller.hideRemoteControl()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        controller.hideRemoteControl()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel(Text(.castRemoteMinimize))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    RemoteMoreOptionsMenu(
                        supportsVideoGravity: controller.state?.supportsVideoGravity == true,
                        videoGravity: controller.state?.videoGravity,
                        onChooseTV: { isShowingPicker = true },
                        onStop: { controller.send(.stop) },
                        onSetVideoGravity: { controller.send(.setVideoGravity($0)) },
                        onDisconnect: {
                            controller.disconnect()
                            dismiss()
                        }
                    )
                    .equatable()
                }
            }
            .sheet(isPresented: $isShowingPicker) {
                SiloControlTargetPickerView(request: nil, controller: controller)
            }
            .alert(
                Text(.remoteReplaceAlertTitle),
                isPresented: Binding(
                    get: { controller.pendingReplace != nil },
                    // Buttons run before the alert dismisses, so Replace has
                    // already taken the pending launch by the time this fires.
                    set: { if !$0 { controller.cancelReplace() } }
                ),
                presenting: controller.pendingReplace
            ) { _ in
                Button(.castReplaceConfirm) { controller.confirmReplace() }
                Button(.commonCancel, role: .cancel) { controller.cancelReplace() }
            } message: { pending in
                Text(pending.message)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            volumeButtons.onVolumeStep = { step in
                controller.stepVolumeOptimistic(step)
            }
            updateVolumeInterception()
        }
        .onDisappear {
            volumeButtons.stop()
        }
        .onChange(of: scenePhase) { updateVolumeInterception() }
        .onChange(of: hasActivePlayback) { updateVolumeInterception() }
        .onChange(of: controller.pendingLaunch?.id) { updateVolumeInterception() }
        .onChange(of: controller.volumeIsMuteOnly) { updateVolumeInterception() }
        .task(id: displayedContentId) {
            await artwork.resolve(contentId: displayedContentId)
        }
    }

    /// A connected-but-idle TV still publishes state, with no content id. It has
    /// no player to route volume at, so commands come back `player_not_ready`;
    /// interception there would only cost the phone its own volume buttons.
    private var hasActivePlayback: Bool {
        controller.hasRemotePlayback
    }

    /// Hardware-volume interception is live only while the scene is active and
    /// the TV is actually playing something: an inactive scene must return the
    /// buttons to the phone, and without playback a press reaches nothing. A
    /// TV that can only mute has no level for the buttons to step.
    private func updateVolumeInterception() {
        if scenePhase == .active, hasActivePlayback, controller.pendingLaunch == nil, !controller.volumeIsMuteOnly {
            volumeButtons.start()
        } else {
            volumeButtons.stop()
        }
    }

    @ViewBuilder
    private var content: some View {
        if controller.isReconnecting {
            reconnectingView
        } else if controller.pendingLaunch != nil || hasActivePlayback {
            RemoteNowPlayingContent(
                state: controller.state,
                pendingLaunch: controller.pendingLaunch,
                clock: controller.clock,
                targetName: devices.roomNames(playing: controller.state?.sessionId) ?? controller.engagedTargetName,
                // A TV with an older app is not among the rooms. Its list would be empty.
                onRooms: devices.roomNames(playing: controller.state?.sessionId) != nil ? showRooms : nil,
                posterURL: foregroundPosterSlot?.url,
                hidesPosterSpoiler: foregroundPosterSlot?.hidesSpoiler(with: spoilers.settings) == true,
                posterAspectRatio: foregroundPosterAspectRatio,
                channelTile: isOnChannel ? controller.pendingLaunch?.channel ?? controller.channelInfo.item?.channel : nil,
                staysLive: devices.isShared(controller.state?.sessionId),
                onPreviousChannel: controller.neighbour(-1) == nil ? nil : { controller.stepChannel(-1) },
                onNextChannel: controller.neighbour(1) == nil ? nil : { controller.stepChannel(1) },
                errorMessage: controller.errorMessage,
                isCancelledOnTV: controller.isCancelledOnTV,
                onCommand: { controller.send($0) },
                onTogglePlayPause: { controller.togglePlayPauseOptimistic() },
                skipIntervals: controller.skipIntervals,
                onSeek: { controller.seekOptimistic(to: $0) },
                onPlayNext: { controller.playNext() },
                volumeIsMuteOnly: controller.volumeIsMuteOnly,
                supportsPlaybackSpeed: controller.supportsPlaybackSpeed,
                onSetVolume: { controller.setVolume($0) },
                onSetMuted: { controller.setMuted($0) }
            )
        } else if controller.state != nil {
            idleConnectedView
        } else {
            connectingView
        }
    }

    private var idleConnectedView: some View {
        VStack(spacing: 18) {
            Image(systemName: "appletvremote.gen4")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(Color.siloOnSurface)
            Text(.castRemoteConnectedTo(controller.activeTarget?.pickerTitle ?? "Silo TV"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
            Text(.castRemoteIdleHint)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.siloSecondaryText)
            // Why what the TV was to play did not start.
            if let error = controller.errorMessage, !error.isEmpty { errorNote(error, isFailure: !controller.isCancelledOnTV) }
            if devices.isAvailable, let active = devices.activeSources.first {
                let label = devices.activeSources.count == 1
                    ? Text(.castPlayingOn(devices.roomNames(for: active)))
                    : Text(.remoteDevicesTitle)
                SiloRemoteRoomsButton(label: label) {
                    SiloRemotePickerPresenter.present(session: active.sessionId)
                }
            }
        }
        .padding(32)
    }

    private func errorNote(_ message: String, isFailure: Bool = true) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(Color.siloOnSurface)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.remoteNote(isFailure: isFailure)))
    }

    private var reconnectingView: some View {
        VStack(spacing: 18) {
            ProgressView()
            Text(.remoteReconnectingTo(controller.lastTarget?.pickerTitle ?? "Silo TV"))
                .font(.headline)
                .foregroundStyle(Color.siloSecondaryText)
            (controller.lastTarget?.transport.isRoku == true
             ? Text(.remoteReconnectRokuHint)
             : Text(.remoteReconnectTvHint))
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.siloSecondaryText)
            Button {
                controller.cancelReconnect()
                dismiss()
            } label: {
                Text(.remoteReconnectStop)
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .tint(Color.siloOnSurface)
        }
        .padding(32)
    }

    private var connectingView: some View {
        VStack(spacing: 18) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.siloSurfaceElevated)
                .frame(width: 150, height: 216)
            if let error = controller.errorMessage, !error.isEmpty {
                errorNote(error)
                Button {
                    isShowingPicker = true
                } label: {
                    Label(.castRemoteChooseTv, systemImage: "tv")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(Color.siloOnSurface)
            } else {
                ProgressView()
                Text(.castRemoteConnectingTo(controller.activeTarget?.pickerTitle ?? "Silo TV"))
                    .font(.headline)
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
        .padding(24)
    }
}

/// The TV can offer either choice alone and in either order. Only a live
/// play_next offer can advance from this panel, even if a next title is known.
struct RemoteNextUp {
    let title: String?
    let seconds: Int?
    let play: SiloControlCommand
    let keepWatching: SiloControlCommand?

    init?(actions: [SiloControlContextAction], title: String?) {
        guard let next = actions.first(where: { $0.name == "play_next" }) else { return nil }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = trimmed?.isEmpty == false ? trimmed : nil
        seconds = next.remainingSeconds.flatMap { $0 > 0 ? $0 : nil }
        play = SiloControlCommand(name: .contextAction, value: next.id)
        keepWatching = actions.first { $0.name == "keep_watching" }.map {
            SiloControlCommand(name: .contextAction, value: $0.id)
        }
    }
}

/// Pure presentational now-playing layout — no controller dependency, so it
/// previews and tests cleanly with mock `SiloControlPlaybackState`.
struct RemoteNowPlayingContent: View {
    let state: SiloControlPlaybackState?
    var pendingLaunch: SiloControlPendingLaunch? = nil
    let clock: RemotePlaybackClock
    let targetName: String?
    /// Opens the rooms picker, where the server has one.
    var onRooms: (() -> Void)? = nil
    let posterURL: String?
    var hidesPosterSpoiler: Bool = false
    var posterAspectRatio: CGFloat = 2.0 / 3.0
    /// Stands for a channel's program without a picture.
    var channelTile: LiveTVChannel? = nil
    /// Together with other rooms a channel has nothing to rewind, and is live.
    var staysLive = false
    /// Nil where this phone's lineup has no such channel.
    var onPreviousChannel: (() -> Void)? = nil
    var onNextChannel: (() -> Void)? = nil
    var errorMessage: String? = nil
    var isCancelledOnTV = false
    let onCommand: (SiloControlCommand) -> Void
    let onTogglePlayPause: () -> Void
    /// The profile's video intervals, or 10/30 on servers without them.
    let skipIntervals: SeekIntervalPair
    let onSeek: (Double) -> Void
    let onPlayNext: () -> Void
    /// The TV can mute but not set a level: a mute toggle replaces the slider.
    var volumeIsMuteOnly = false
    /// False for a TV that can't change speed: the speed menu is hidden.
    var supportsPlaybackSpeed = true
    let onSetVolume: (Double) -> Void
    let onSetMuted: (Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var scrubPreview: Double?
    @State private var scrubSettleTask: Task<Void, Never>?
    @State private var volumePreview: Double?
    @State private var volumePacer = RemoteVolumePacer()

    /// True while connecting, handing off, or loading the first frame of a
    /// newly chosen item on the TV.
    private var isTransitioning: Bool {
        if pendingLaunch != nil { return true }
        guard let state else { return true }
        return state.isStarting
    }

    /// The channel stays when its program changes.
    private var activeContentId: String? {
        pendingLaunch?.channel?.id ?? pendingLaunch?.contentId ?? state?.channel?.id ?? state?.contentId
    }

    /// The channel on the TV. Nil while another is on its way.
    private var channel: SiloControlChannelState? { pendingLaunch == nil ? state?.channel : nil }
    private var isOnChannel: Bool { channel != nil || pendingLaunch?.channel != nil }
    private var canSeek: Bool { channel?.canSeek ?? true }

    private var duration: Double {
        state?.duration ?? 0
    }

    private var isLoadingOrBuffering: Bool {
        isTransitioning || state?.isLoading == true || state?.isBuffering == true
    }

    private var displayedError: String? {
        if let stateError = state?.error, !stateError.isEmpty { return stateError }
        if let errorMessage, !errorMessage.isEmpty { return errorMessage }
        return nil
    }

    private var transitionAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)
    }

    var body: some View {
        GeometryReader { proxy in
            if Self.splits(proxy.size, isPhoneIdiom: UIDevice.current.userInterfaceIdiom == .phone) {
                splitLayout(in: proxy.size)
            } else {
                stackedLayout(in: proxy.size)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                playingOnPill
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .siloHorizontalOnlyAxis()
            .siloHiddenToolbarBackground()
        }
        .animation(transitionAnimation, value: isTransitioning)
        .animation(transitionAnimation, value: activeContentId)
        .onChange(of: activeContentId) { clearInputPreviews() }
        .onChange(of: pendingLaunch?.id) { clearInputPreviews() }
        .onChange(of: isTransitioning) { clearInputPreviews() }
        .onChange(of: state?.sessionId) { clearInputPreviews() }
        .onDisappear { clearInputPreviews() }
    }

    /// A landscape phone window (Open Duo landscape, Closed Duo landscape, and
    /// regular iPhone landscape) puts what's playing beside the controls
    /// instead of crushing the stacked portrait layout into short height. iPad
    /// keeps the stacked remote in its portrait-proportioned sheet.
    static func splits(_ size: CGSize, isPhoneIdiom: Bool) -> Bool {
        isPhoneIdiom
            && size.width > size.height
            && ((size.width >= 560 && size.width >= size.height * 1.15)
                || (size.width >= 480 && size.height < 520))
    }

    private var resolvedPosterAspectRatio: CGFloat {
        posterAspectRatio > 0 ? posterAspectRatio : (2.0 / 3.0)
    }

    private var nextUp: RemoteNextUp? {
        guard !isTransitioning, let state else { return nil }
        return RemoteNextUp(actions: state.contextActions ?? [], title: state.nextEpisodeTitle)
    }

    private func stackedLayout(in size: CGSize) -> some View {
        let compact = size.height < 680
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                artworkArea(maxWidth: nil, maxHeight: 300, cornerRadius: 16)
                    .padding(.vertical, compact ? 6 : 12)
                titleBlock(alignment: .center)
                if let nextUp {
                    nextUpPanel(nextUp)
                        .padding(.top, compact ? 10 : 18)
                }
                scrubber.padding(.top, compact ? 12 : 24)
                transport.padding(.top, compact ? 12 : 20)
                volumeRow(fullWidth: false).padding(.top, compact ? 12 : 20)
                secondaryControls(inGlassDock: false).padding(.top, compact ? 12 : 20)
                errorRow
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
            .frame(minHeight: size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // The artwork takes the space left above the controls. Keeping its ideal
    // height small lets the console scroll only when the controls need it.
    private func artworkArea(maxWidth: CGFloat?, maxHeight: CGFloat, cornerRadius: CGFloat) -> some View {
        Color.clear
            .frame(minHeight: 72)
            .overlay {
                artwork(maxWidth: maxWidth, maxHeight: maxHeight, cornerRadius: cornerRadius)
            }
            .overlay(alignment: .bottom) {
                if nextUp == nil { contextualActions }
            }
    }

    private func splitLayout(in size: CGSize) -> some View {
        let isCompactHeight = size.height < 520
        let isNarrowLandscape = size.width < 660
        let isWideArtwork = resolvedPosterAspectRatio >= 1.0
        let columnSpacing: CGFloat = isNarrowLandscape ? 22 : (isCompactHeight ? 28 : 44)
        let horizontalPadding: CGFloat = isNarrowLandscape ? 18 : (isCompactHeight ? 24 : 36)
        let verticalPadding: CGFloat = isCompactHeight ? 12 : 20
        let artMaxHeight = isWideArtwork
            ? min(size.height * (isCompactHeight ? 0.62 : 0.54), isCompactHeight ? 220 : 300)
            : min(size.height * (isCompactHeight ? 0.78 : 0.72), isCompactHeight ? 300 : 460)
        let artMaxWidth: CGFloat = if isNarrowLandscape {
            isWideArtwork ? min(size.width * 0.36, 210) : min(size.width * 0.32, 180)
        } else {
            isWideArtwork
                ? min(size.width * 0.44, isCompactHeight ? 320 : 410)
                : min(size.width * 0.38, isCompactHeight ? 220 : 320)
        }

        return HStack(alignment: .center, spacing: columnSpacing) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    artworkArea(
                        maxWidth: artMaxWidth,
                        maxHeight: artMaxHeight,
                        cornerRadius: isCompactHeight ? 16 : 22
                    )
                    if let nextUp { nextUpPanel(nextUp) }
                }
                .frame(minHeight: max(0, size.height - 2 * verticalPadding))
            }
            .scrollBounceBehavior(.basedOnSize)
            // Let the artwork shadow fade past the column edges, but keep
            // scrolled content inside the vertical bounds of the remote.
            .scrollClipDisabled()
            .clipShape(Rectangle().scale(x: 2, y: 1))
            .frame(maxWidth: isNarrowLandscape ? artMaxWidth : .infinity)

            ViewThatFits(in: .vertical) {
                splitControlsConsole(compact: isCompactHeight)
                ScrollView(.vertical, showsIndicators: false) {
                    splitControlsConsole(compact: isCompactHeight)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: 860, maxHeight: .infinity)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
    }

    private func splitControlsConsole(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            titleBlock(alignment: .leading)
            scrubber
                .padding(.top, compact ? 12 : 24)
            transport
                .frame(maxWidth: .infinity)
                .padding(.top, compact ? 10 : 18)
            volumeRow(fullWidth: true)
                .frame(maxWidth: .infinity)
                .padding(.top, compact ? 12 : 22)
            secondaryControls(inGlassDock: true)
                .padding(.top, compact ? 12 : 22)
            errorRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var errorRow: some View {
        if let error = displayedError, !error.isEmpty {
            errorBanner(error).padding(.top, 12)
        }
    }

    private func artwork(
        maxWidth: CGFloat?,
        maxHeight: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        let aspectRatio = resolvedPosterAspectRatio
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return ZStack {
            Group {
                if let posterURL, !posterURL.isEmpty {
                    AsyncImageView(url: posterURL, contentMode: .fill)
                        .episodeSpoilerBlur(hidesPosterSpoiler)
                } else {
                    if let channelTile {
                        Color.siloSurfaceElevated.overlay { LiveTVChannelTile(channel: channelTile, size: 88) }
                    } else if isTransitioning {
                        LinearGradient(colors: [Color.indigo.opacity(0.18), Color.siloPrimary.opacity(0.18), Color.siloSurface],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                            .overlay {
                                GeometryReader { geo in
                                    SiloControlLoadingMark(size: min(geo.size.width * 0.46, geo.size.height * 0.5, 96))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                    } else {
                        Color.siloSurfaceElevated.overlay {
                            Image(systemName: "tv")
                                .font(.system(size: 36, weight: .medium))
                                .foregroundStyle(Color.siloSecondaryText)
                        }
                    }
                }
            }
            .id(posterURL ?? activeContentId ?? "placeholder")
            .transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: posterURL)
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .scaleEffect(isTransitioning && !reduceMotion ? 0.97 : 1.0)
        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
        .frame(maxWidth: maxWidth, maxHeight: maxHeight)
    }

    private func nextUpPanel(_ prompt: RemoteNextUp) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Group {
                    if let seconds = prompt.seconds {
                        Label {
                            Text(.watchPartyNextCountdown(LocaleFormat.integer(seconds, locale: locale)))
                                .monospacedDigit()
                        } icon: {
                            Image(systemName: "timer")
                        }
                    } else {
                        Text(.upNextHeading)
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.siloOnSurface.opacity(0.8))
                if let title = prompt.title {
                    Text(verbatim: title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                }
            }
            .accessibilityElement(children: .combine)
            ViewThatFits(in: .horizontal) {
                if dynamicTypeSize < .xxLarge {
                    HStack(spacing: 10) { nextUpButtons(prompt) }
                }
                VStack(spacing: 8) { nextUpButtons(prompt) }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
        }
        .foregroundStyle(Color.siloOnSurface)
        .padding(14)
        .frame(maxWidth: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white.opacity(0.08), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 1) }
    }

    @ViewBuilder
    private func nextUpButtons(_ prompt: RemoteNextUp) -> some View {
        Button {
            onCommand(prompt.play)
        } label: {
            Label(.watchPartyNextPlayNow, systemImage: "play.fill")
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(Color.siloBackground)
                .background(Color.siloOnSurface, in: Capsule())
        }
        if let keepWatching = prompt.keepWatching {
            Button {
                onCommand(keepWatching)
            } label: {
                Text(.upNextKeepWatching)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.white.opacity(0.12), in: Capsule())
            }
        }
    }

    private var contextualActions: some View {
        let actions = isTransitioning ? [] : state?.contextActions ?? []
        return ZStack {
            HStack(spacing: 10) {
                ForEach(actions) { action in
                    if let label = action.label {
                        Button {
                            onCommand(SiloControlCommand(name: .contextAction, value: action.id))
                        } label: {
                            HStack(spacing: 5) {
                                Text(label).lineLimit(2)
                                if let seconds = action.remainingSeconds, seconds > 0 {
                                    Text(verbatim: LocaleFormat.integer(seconds)).monospacedDigit()
                                        .contentTransition(.numericText(countsDown: true))
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                    }
                }
            }
            .foregroundStyle(Color.siloOnSurface)
            .padding(.bottom, 6)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: actions.map(\.id))
    }

    private var displayTitleText: Text {
        if let pending = pendingLaunch {
            if let title = pending.title, !title.isEmpty {
                return Text(verbatim: title)
            }
            return Text(.commonLoading)
        }
        if let state, !state.title.isEmpty, state.title != "Loading" {
            return Text(verbatim: state.title)
        }
        return Text(.commonLoading)
    }

    private var displaySubtitle: String? {
        if let pending = pendingLaunch {
            return pending.subtitle
        }
        guard let subtitle = state?.subtitle, !subtitle.isEmpty else { return nil }
        return subtitle
    }

    private func titleBlock(alignment: HorizontalAlignment) -> some View {
        let textAlignment: TextAlignment = alignment == .leading ? .leading : .center
        return VStack(alignment: alignment, spacing: 4) {
            displayTitleText
                .font(alignment == .leading ? .title2.weight(.bold) : .title2.weight(.semibold))
                .multilineTextAlignment(textAlignment)
                .lineLimit(2)
                .foregroundStyle(Color.siloOnSurface)
                .contentTransition(.opacity)
            if let subtitle = displaySubtitle {
                Text(verbatim: subtitle)
                    .font(.subheadline)
                    .multilineTextAlignment(textAlignment)
                    .lineLimit(2)
                    .foregroundStyle(Color.siloSecondaryText)
                    .contentTransition(.opacity)
            }
        }
        .frame(maxWidth: alignment == .leading ? .infinity : nil, alignment: Alignment(horizontal: alignment, vertical: .center))
    }

    @ViewBuilder
    private var playingOnPill: some View {
        if isTransitioning {
            HStack(spacing: 7) {
                Image(systemName: "appletvremote.gen4")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.siloPrimary)
                transitionStatusLabel
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background {
                Capsule()
                    .fill(Color.siloPrimary.opacity(0.18))
            }
            .overlay {
                Capsule()
                    .strokeBorder(Color.siloPrimary.opacity(0.4), lineWidth: 1)
            }
            .transition(.opacity)
        } else if let onRooms {
            let label = targetName.map { Text(.castPlayingOn($0)) } ?? Text(.remoteDevicesTitle)
            let shortLabel = targetName.map { Text(verbatim: $0) } ?? label
            SiloRemoteRoomsButton(label: dynamicTypeSize >= .xLarge ? shortLabel : label, action: onRooms)
                .accessibilityLabel(label)
                .transition(.opacity)
        } else if let targetName, !targetName.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "appletvremote.gen4")
                    .font(.system(size: 12, weight: .semibold))
                Text(.castPlayingOn(targetName))
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(Color.siloSecondaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.siloChromeRestingFill))
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var transitionStatusLabel: some View {
        let resolvedTarget = targetName.flatMap { $0.isEmpty ? nil : $0 }
        if pendingLaunch?.phase == .connecting {
            Text(.castRemoteConnectingTo(resolvedTarget ?? "Silo TV"))
        } else {
            let phaseLabel: LocalizedStringResource = {
                if let pending = pendingLaunch {
                    if pending.isSwitching {
                        return .playerHudQualitySwitching
                    }
                    if pending.hasSeenTargetLoading {
                        return .commonLoading
                    }
                    return .downloadsActiveRowStarting
                }
                return .commonLoading
            }()
            HStack(spacing: 5) {
                Text(phaseLabel)
                if let resolvedTarget {
                    Text(verbatim: "·")
                        .foregroundStyle(Color.siloSecondaryText)
                    Text(verbatim: resolvedTarget)
                        .foregroundStyle(Color.siloSecondaryText)
                }
            }
        }
    }

    /// The timeline and transport read left to right in every language.
    private var scrubber: some View { scrubberContent.mediaLayoutDirection() }

    private var scrubberContent: some View {
        ZStack {
            if isTransitioning {
                VStack(spacing: 12) {
                    SiloControlShimmerProgressBar(height: 5)
                    HStack {
                        Text(verbatim: "--:--")
                        Spacer()
                        Text(verbatim: "--:--")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.siloSecondaryText.opacity(0.45))
                }
                .padding(.vertical, 12)
                .transition(.opacity)
            } else if let channel {
                RemoteChannelTimeline(
                    channel: channel, staysLive: staysLive, clock: clock, preview: $scrubPreview, onCommit: commitScrub,
                    onGoLive: { onCommand(.goLive) }
                )
                .transition(.opacity)
            } else {
                // Ticks only while playing; a paused clock's time doesn't move.
                TimelineView(.animation(minimumInterval: 0.25, paused: !clock.isPlaying())) { ctx in
                    let live = scrubPreview ?? clock.displayTime(asOf: ctx.date)
                    VStack(spacing: 8) {
                        Slider(
                            value: Binding(get: { live }, set: { scrubPreview = $0 }),
                            in: 0...max(duration, 1),
                            onEditingChanged: { editing in
                                if !editing { commitScrub() }
                            }
                        )
                        .tint(Color.siloOnSurface)
                        .disabled(duration <= 0)
                        .accessibilityLabel(Text(.playerProgressPosition))
                        .accessibilityValue(PlayerTimeFormatter.formatHMS(live))

                        HStack {
                            Text(PlayerTimeFormatter.formatHMS(live))
                            Spacer()
                            Text(remainingLabel(live: live))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.siloSecondaryText)
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(minHeight: 54)
        // The slider's end-of-edit callback is not guaranteed: a tap that
        // lands elsewhere while the finger is still down (play/pause, the
        // mini-bar) can swallow the touch-up, and SwiftUI then never reports
        // `editing == false`. The preview would stay pinned and every later
        // drag would be ignored as "still editing". So the value stream is
        // the commit signal too: once it goes quiet the seek is sent, and the
        // slider is released whether or not the callback ever comes.
        .onChange(of: scrubPreview) { _, value in
            guard value != nil else { return }
            scrubSettleTask?.cancel()
            scrubSettleTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                commitScrub()
            }
        }
    }

    /// Sends the scrubbed position once and releases the slider. Safe to
    /// call from both the settle timer and the end-of-edit callback: the
    /// preview is cleared before sending so the second caller finds nothing.
    private func commitScrub() {
        scrubSettleTask?.cancel()
        scrubSettleTask = nil
        guard let target = scrubPreview else { return }
        scrubPreview = nil
        onSeek(target)
    }

    private func remainingLabel(live: Double) -> String {
        guard duration > 0 else { return PlayerTimeFormatter.formatHMS(duration) }
        return "-" + PlayerTimeFormatter.formatHMS(max(0, duration - live))
    }

    /// The clock already shows the last optimistic seek, so repeated presses
    /// build on the requested target.
    private func skip(_ direction: SeekDirection) {
        let seconds = Double(skipIntervals[direction])
        let target = RelativeSeek.target(
            current: clock.displayTime(),
            pending: nil,
            delta: direction == .backward ? -seconds : seconds,
            duration: duration
        )
        onSeek(channel.map { $0.clamped(target) } ?? target)
    }

    private var transport: some View { transportContent.mediaLayoutDirection() }

    private var transportContent: some View {
        let hasNext = !isTransitioning && state?.hasNextEpisode == true
        return HStack(spacing: 28) {
            if hasNext {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 24, weight: .regular))
                    .hidden()
            }
            if isOnChannel {
                channelButton("chevron.down", label: .tvPlayerChannelDown, id: "remote.channel-down", action: onPreviousChannel)
            }

            Button {
                skip(.backward)
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: skipIntervals.backward))
                    .font(.system(size: 30, weight: .regular))
            }
            .opacity(isTransitioning || !canSeek ? 0.32 : 1.0)
            .disabled(isTransitioning || !canSeek)
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: skipIntervals.backward))

            Button {
                onTogglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.siloOnSurface)
                        .frame(width: 64, height: 64)
                    if isLoadingOrBuffering && !isTransitioning {
                        SiloControlLoadingRing(
                            diameter: 28,
                            lineWidth: 3.2,
                            color: Color.siloBackground,
                            trackColor: Color.siloBackground.opacity(0.18)
                        )
                        .transition(.opacity)
                    } else {
                        Image(systemName: !isTransitioning && clock.isPlaying() ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(Color.siloBackground)
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                            .transition(.opacity)
                    }
                }
                .frame(width: 74, height: 74)
            }
            .buttonStyle(RemoteCenterTransportButtonStyle())
            .opacity(isTransitioning || channel?.canPause == false ? 0.42 : 1)
            .disabled(isTransitioning || channel?.canPause == false)
            .accessibilityLabel(
                isLoadingOrBuffering
                    ? Text(.commonLoading)
                    : (clock.isPlaying() ? Text(.playerAudioPause) : Text(.playerAudioPlay))
            )

            Button {
                skip(.forward)
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: skipIntervals.forward))
                    .font(.system(size: 30, weight: .regular))
            }
            .opacity(isTransitioning || !canSeek ? 0.32 : 1.0)
            .disabled(isTransitioning || !canSeek)
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: skipIntervals.forward))

            if isOnChannel {
                channelButton("chevron.up", label: .tvPlayerChannelUp, id: "remote.channel-up", action: onNextChannel)
            }

            if hasNext {
                Button { onPlayNext() } label: {
                    Image(systemName: "forward.end.fill").font(.system(size: 24, weight: .regular))
                }
                .accessibilityLabel(state?.nextEpisodeTitle.map { Text(.castRemoteNextNamed($0)) } ?? Text(.castRemoteNextEpisode))
            }
        }
        .foregroundStyle(Color.siloOnSurface)
        .buttonStyle(.plain)
    }

    /// Works while a channel is on its way too, to go past it.
    private func channelButton(
        _ symbol: String, label: LocalizedStringResource, id: String, action: (() -> Void)?
    ) -> some View {
        Button { action?() } label: {
            Image(systemName: symbol)
                .font(.system(size: 24, weight: .semibold))
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
        .opacity(action == nil ? 0.32 : 1)
        .disabled(action == nil)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func volumeRow(fullWidth: Bool) -> some View {
        Group {
            if volumeIsMuteOnly {
                muteToggle
            } else {
                volumeSlider(fullWidth: fullWidth)
            }
        }
        .opacity(isTransitioning ? 0.35 : 1.0)
        .disabled(isTransitioning)
    }

    private var isMuted: Bool { state?.isMuted ?? false }
    private var volumeLevel: Double { state?.volume ?? 1.0 }

    private var muteToggle: some View {
        Button { onSetMuted(!isMuted) } label: {
            Label(isMuted ? LocalizedStringResource.castRemoteUnmute : .castRemoteMute,
                  systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color.siloChromeRestingFill))
        }
        .foregroundStyle(Color.siloOnSurface)
        .buttonStyle(.plain)
    }

    private func clearInputPreviews() {
        scrubSettleTask?.cancel()
        scrubPreview = nil
        volumePacer.cancel()
        volumePreview = nil
    }

    private func previewVolume(_ value: Double) {
        guard !isTransitioning else { return }
        volumePreview = value
        volumePacer.move(to: value) {
            volumePreview = nil
            onSetVolume($0)
        }
    }

    private func volumeSlider(fullWidth: Bool) -> some View {
        HStack(spacing: 14) {
            Button {
                volumePacer.flush()
                onSetMuted(!isMuted)
            } label: {
                Image(systemName: isMuted || volumeLevel <= 0.001
                      ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 28)
            }
            .accessibilityLabel(isMuted ? Text(.castRemoteUnmute) : Text(.castRemoteMute))

            Slider(
                value: Binding(
                    get: { volumePreview ?? (isMuted ? 0 : volumeLevel) },
                    set: { previewVolume($0) }
                ),
                in: 0...1,
                onEditingChanged: { if !$0 { volumePacer.flush() } }
            )
            .tint(Color.siloOnSurface)
            .accessibilityLabel(Text(.remoteVolume))
            .accessibilityValue(Text(.remoteVolumePercent(LocaleFormat.integer(Int((isMuted ? 0 : volumeLevel) * 100)))))

            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 28)
                .foregroundStyle(Color.siloOnSurface.opacity(0.55))
        }
        .frame(maxWidth: fullWidth ? .infinity : 280)
        .foregroundStyle(Color.siloOnSurface)
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func secondaryControls(inGlassDock: Bool) -> some View {
        if let state {
            let menus = RemoteOptionMenus(
                model: RemoteMenuModel(state: state, supportsPlaybackSpeed: supportsPlaybackSpeed),
                onCommand: onCommand
            )
            .equatable()
            .opacity(isTransitioning ? 0.35 : 1.0)
            .disabled(isTransitioning)

            if inGlassDock {
                let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                menus
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                    .siloGlass(in: shape, tint: .white.opacity(0.03))
                    .overlay {
                        shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                    }
            } else {
                menus
            }
        } else {
            // Reserve height during an initial launch so the layout stays
            // anchored when menus appear after playback starts.
            Color.clear
                .frame(height: inGlassDock ? 64 : 44)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(Color.siloOnSurface)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.remoteNote(isFailure: message != errorMessage || !isCancelledOnTV)))
    }
}

private extension Color {
    /// Behind a message of the remote. A Back on the TV is no failure.
    static func remoteNote(isFailure: Bool) -> Color { isFailure ? .siloError.opacity(0.9) : .siloSurfaceElevated }
}

/// A channel's time line: from the earliest moment it still has to live, which
/// moves on. Without one there is only the way to live.
private struct RemoteChannelTimeline: View {
    let channel: SiloControlChannelState
    let staysLive: Bool
    let clock: RemotePlaybackClock
    @Binding var preview: Double?
    let onCommit: () -> Void
    let onGoLive: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.25, paused: !clock.isPlaying())) { context in
            let position = channel.clamped(preview ?? clock.displayTime(asOf: context.date))
            let behind = channel.behind(at: position)
            let isPlaying = clock.isPlaying(asOf: context.date)
            let isLive = staysLive && isPlaying || channel.isLive(at: position, isPlaying: isPlaying)
            VStack(spacing: 8) {
                if let start = channel.seekStart, let live = channel.livePosition {
                    Slider(
                        // Little of a channel that just began makes seconds look long.
                        value: Binding(get: { preview == nil && isLive ? live : position }, set: { preview = $0 }),
                        in: start...max(live, start + 1),
                        onEditingChanged: { if !$0 { onCommit() } }
                    )
                    .tint(Color.siloOnSurface)
                    .accessibilityLabel(Text(.playerProgressPosition))
                    .accessibilityValue(isLive ? Text(.tvPlayerLive) : Text(.tvLiveAtPosition(spoken(behind ?? 0))))
                }
                HStack {
                    if !isLive, channel.seekStart != nil, let behind {
                        Text(verbatim: "-" + PlayerTimeFormatter.formatHMS(behind)).monospacedDigit()
                    }
                    Spacer()
                    if isLive {
                        HStack(spacing: 5) {
                            Circle().fill(.red).frame(width: 7, height: 7)
                            Text(.tvPlayerLive).fontWeight(.semibold)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        Button(action: onGoLive) {
                            Text(.tvPlayerGoLive)
                                .fontWeight(.semibold)
                                .foregroundStyle(Color.siloOnSurface)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 32)
                                .background(Capsule().fill(Color.siloChromeRestingFill))
                                .contentShape(Rectangle().inset(by: -6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("remote.go-live")
                    }
                }
                .font(.caption)
                .foregroundStyle(Color.siloSecondaryText)
                // The line stays where it is when the button comes.
                .frame(height: 32)
            }
        }
    }

    private func spoken(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded()).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale)
        )
    }
}

extension SiloControlPlaybackState {
    /// The first picture is still to come.
    var isStarting: Bool { isLoading && !isPlaying && duration <= 0 }
}

extension SiloControlChannelState {
    var canSeek: Bool { seekStart != nil && livePosition != nil }

    /// How far behind live still counts as live. A scheduled channel's file
    /// starts some seconds late by itself.
    var liveTolerance: Double {
        kind == Kind.scheduled ? LiveChannelSeek.behindLiveSeconds : LiveTVRewind.behindLive
    }

    /// Nil while the TV does not say where live is.
    func behind(at position: Double) -> Double? { livePosition.map { max(0, $0 - position) } }

    /// Not known is not live. "Go to live" is offered then, and always works.
    func isLive(at position: Double, isPlaying: Bool) -> Bool {
        isPlaying && behind(at: position).map { $0 <= liveTolerance } == true
    }

    func clamped(_ seconds: Double) -> Double {
        guard let seekStart, let livePosition else { return seconds }
        return min(max(seconds, seekStart), max(seekStart, livePosition))
    }
}

/// What the remote's option menus show, and nothing that ticks. The TV sends
/// its full playback state twice a second, and menus built from the whole
/// state were rebuilt on every frame: an open menu pulsed, and a long one lost
/// its scroll position or closed. Built from this, a menu changes only when
/// something it shows changes.
struct RemoteMenuModel: Equatable {
    let audioTracks: [SiloControlTrack]
    let subtitleTracks: [SiloControlTrack]
    let selectedAudioTrackId: Int64?
    let selectedSubtitleTrackId: Int64?
    let subtitleDelay: Int?
    let subtitlePosition: String?
    let qualityOptions: [SiloControlOption]
    let activeQualityId: String
    let isQualitySwitching: Bool
    let playbackSpeed: Double
    let supportsPlaybackSpeed: Bool

    init(state: SiloControlPlaybackState, supportsPlaybackSpeed: Bool = true) {
        audioTracks = state.audioTracks
        subtitleTracks = state.subtitleTracks
        selectedAudioTrackId = state.selectedAudioTrackId
        selectedSubtitleTrackId = state.selectedSubtitleTrackId
        subtitleDelay = state.supportsSubtitleDelay == true ? state.subtitleSyncMs : nil
        subtitlePosition = state.supportsSubtitlePosition == true ? state.subtitlePosition : nil
        qualityOptions = state.qualityOptions
        activeQualityId = state.activeQualityId
        isQualitySwitching = state.isQualitySwitching
        playbackSpeed = state.playbackSpeed
        self.supportsPlaybackSpeed = supportsPlaybackSpeed
    }
}

/// The Quality, Audio, Subtitles and Speed menus. Equality looks only at the
/// model (the command closure can't be compared), so `.equatable()` skips
/// re-rendering them while just the playhead moves.
private struct RemoteOptionMenus: View, Equatable {
    let model: RemoteMenuModel
    let onCommand: (SiloControlCommand) -> Void

    /// The TV's own menu has these. It does not say how fast it can go, and
    /// none plays video faster than 2×.
    private var speedOptions: [Double] {
        PlaybackSpeedOptions.choices(current: model.playbackSpeed, maximum: max(2, model.playbackSpeed))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if !model.qualityOptions.isEmpty { qualityMenu }
            if !model.audioTracks.isEmpty { audioMenu }
            if !model.subtitleTracks.isEmpty || model.subtitleDelay != nil || model.subtitlePosition != nil {
                subtitleMenu
            }
            if model.supportsPlaybackSpeed { speedMenu }
        }
        // These menus open upward from the bottom of the screen, where iOS
        // would otherwise list their items in reverse.
        .menuOrder(.fixed)
    }

    private var audioMenu: some View {
        Menu {
            ForEach(model.audioTracks) { track in
                Button { onCommand(.selectAudioTrack(track.trackId)) } label: {
                    Label(track.title, systemImage: model.selectedAudioTrackId == track.trackId ? "checkmark" : "waveform")
                }
            }
        } label: { RemoteChipLabel(systemImage: "waveform", caption: .castRemoteAudio) }
        .accessibilityValue(model.audioTracks.first(where: { $0.trackId == model.selectedAudioTrackId }).map { Text($0.title) } ?? Text(.remoteAudioNone))
    }

    private var subtitleMenu: some View {
        Menu {
            Button { onCommand(.selectSubtitleTrack(nil)) } label: {
                Label(.castSubtitlesOff, systemImage: model.selectedSubtitleTrackId == nil ? "checkmark" : "captions.bubble")
            }
            ForEach(model.subtitleTracks) { track in
                Button { onCommand(.selectSubtitleTrack(track.trackId)) } label: {
                    Label(track.title, systemImage: model.selectedSubtitleTrackId == track.trackId ? "checkmark" : "captions.bubble")
                }
            }
            if let delay = model.subtitleDelay {
                let current = min(10_000, max(-10_000, delay))
                Menu {
                    ForEach([-500, -100, 0, 100, 500], id: \.self) { offset in
                        let next = offset == 0 ? 0 : current + offset
                        Button {
                            onCommand(.setSubtitleSyncMs(next))
                        } label: {
                            Text(verbatim: (offset > 0 ? "+" : "") + LocaleFormat.integer(offset) + " ms")
                        }
                        .disabled(!(-10_000...10_000).contains(next) || next == current)
                    }
                } label: {
                    Text(verbatim: AppLanguage.string(.playerSettingsSubtitleDelayTitle) + " · " + LocaleFormat.integer(current) + " ms")
                }
            }
            if let position = model.subtitlePosition {
                Menu {
                    ForEach(SubtitlePositionPreset.allCases) { option in
                        Button {
                            onCommand(.setSubtitlePosition(option.rawValue))
                        } label: {
                            Label(option.labelResource, systemImage: option.rawValue == position ? "checkmark" : "captions.bubble")
                        }
                    }
                } label: { Text(.playerHudPickerSubtitlePosition) }
            }
        } label: { RemoteChipLabel(systemImage: "captions.bubble", caption: .castSubtitlesTitle) }
        .accessibilityValue(model.subtitleTracks.first(where: { $0.trackId == model.selectedSubtitleTrackId }).map { Text($0.title) } ?? Text(.castSubtitlesOff))
    }

    private var qualityMenu: some View {
        Menu {
            ForEach(model.qualityOptions) { option in
                Button { onCommand(.setQuality(option.id)) } label: {
                    Label(option.label, systemImage: model.activeQualityId == option.id ? "checkmark" : "slider.horizontal.3")
                }
            }
        } label: { RemoteChipLabel(systemImage: "slider.horizontal.3", caption: .castRemoteQuality) }
        .accessibilityValue(model.qualityOptions.first(where: { $0.id == model.activeQualityId })?.label ?? model.activeQualityId)
        .disabled(model.isQualitySwitching)
    }

    private var speedMenu: some View {
        Menu {
            ForEach(speedOptions, id: \.self) { speed in
                Button { onCommand(.setPlaybackSpeed(speed)) } label: {
                    Label(PlaybackSpeedOptions.label(speed), systemImage: abs(model.playbackSpeed - speed) < 0.01 ? "checkmark" : "speedometer")
                }
            }
        } label: { RemoteChipLabel(systemImage: "speedometer", caption: .playerSettingsSpeed) }
        .accessibilityValue(PlaybackSpeedOptions.label(model.playbackSpeed))
    }
}

/// The toolbar's "More options" menu. The enclosing view re-renders on every
/// state frame, so this is compared on what it shows, for the same reason as
/// `RemoteOptionMenus`.
private struct RemoteMoreOptionsMenu: View, Equatable {
    let supportsVideoGravity: Bool
    let videoGravity: String?
    let onChooseTV: () -> Void
    let onStop: () -> Void
    let onSetVideoGravity: (String) -> Void
    let onDisconnect: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.supportsVideoGravity == rhs.supportsVideoGravity
            && lhs.videoGravity == rhs.videoGravity
    }

    var body: some View {
        Menu {
            Button(action: onChooseTV) {
                Label(.castRemoteChooseDifferentTv, systemImage: "tv")
            }
            Button(action: onStop) {
                Label(.castRemoteStopPlayback, systemImage: "stop.fill")
            }
            if supportsVideoGravity {
                Menu {
                    ForEach(VideoGravity.allCases, id: \.rawValue) { gravity in
                        Button { onSetVideoGravity(gravity.rawValue) } label: {
                            Label(gravity.label, systemImage: videoGravity == gravity.rawValue ? "checkmark" : "rectangle.inset.filled")
                        }
                    }
                } label: {
                    Label(.castRemoteAspectRatio, systemImage: "rectangle.inset.filled")
                }
            }
            Divider()
            Button(role: .destructive, action: onDisconnect) {
                Label(.castRemoteDisconnect, systemImage: "tv.slash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
        }
        .accessibilityLabel(Text(.castRemoteMoreOptions))
    }
}

private struct RemoteChipLabel: View {
    let systemImage: String
    let caption: LocalizedStringResource

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .regular))
                .frame(height: 22)
            Text(caption)
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(Color.siloOnSurface.opacity(0.9))
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// Keep the center button still while the disabled Play glyph is visible.
private struct RemoteCenterTransportButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

#if DEBUG
private extension SiloControlPlaybackState {
    static func previewPlaying() -> SiloControlPlaybackState {
        SiloControlPlaybackState(
            contentId: "preview", sessionId: "s1", title: "The Bear", // i18n-ignore: debug preview data
            subtitle: "Season 3 · Episode 4 · Children", // i18n-ignore: debug preview data
            isPlaying: true, isLoading: false, isBuffering: false,
            currentTime: 1104, duration: 2895,
            audioTracks: [SiloControlTrack(kind: "audio", trackId: 1, title: "English 5.1", detail: "AC-3")], // i18n-ignore: debug preview data
            subtitleTracks: [SiloControlTrack(kind: "subtitle", trackId: 10, title: "English", detail: nil)], // i18n-ignore: debug preview data
            selectedAudioTrackId: 1, selectedSubtitleTrackId: nil,
            qualityOptions: [SiloControlOption(id: "auto", label: "Auto", detail: nil), // i18n-ignore: debug preview data
                             SiloControlOption(id: "1080", label: "1080p", detail: nil)], // i18n-ignore: debug preview data
            activeQualityId: "auto", isQualitySwitching: false,
            playbackSpeed: 1.0, videoGravity: VideoGravity.fit.rawValue, hdrEnabled: false,
            supportsVideoGravity: true,
            volume: 0.8,
            isMuted: false,
            hasNextEpisode: true,
            nextEpisodeTitle: "Forks",
            error: nil
        )
    }
}

#Preview("Now Playing") {
    ZStack {
        SiloControlArtworkBackground(urlString: nil)
        RemoteNowPlayingContent(
            state: .previewPlaying(),
            clock: RemotePlaybackClock(),
            targetName: "Living Room",
            posterURL: nil,
            onCommand: { _ in },
            onTogglePlayPause: {},
            skipIntervals: SeekIntervalSurface.videoRemoteControl.legacy,
            onSeek: { _ in },
            onPlayNext: {},
            onSetVolume: { _ in },
            onSetMuted: { _ in }
        )
    }
    .preferredColorScheme(.dark)
}
#endif
#endif
