#if os(iOS)
import Foundation
import SwiftUI

extension View {
    /// Shows the TV remote as a sheet, or over the whole window where an
    /// iPhone sheet can't fill it. On the iPhone Duo's open display iOS 27.1
    /// caps a sheet at about 650pt wide, and on its folded screen the sheet
    /// is an inset card with the page showing at its edges, so on both the
    /// remote covers the window. Its Minimize button closes it.
    ///
    /// When `coversWindow` changes while the remote is up, it moves between
    /// the two, and the one it leaves must not close it.
    func siloRemoteControl(
        isPresented: Binding<Bool>,
        coversWindow: Bool,
        controller: SiloControlClient,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        let covers = coversWindow && UIDevice.current.userInterfaceIdiom == .phone
        return sheet(isPresented: Binding(
            get: { isPresented.wrappedValue && !covers },
            set: { if $0 || !covers { isPresented.wrappedValue = $0 } }
        ), onDismiss: onDismiss) {
            SiloControlRemoteView(controller: controller)
                .presentationDetents([.large])
        }
        .fullScreenCover(isPresented: Binding(
            get: { isPresented.wrappedValue && covers },
            set: { if $0 || covers { isPresented.wrappedValue = $0 } }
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
    @State private var volumeButtons = RemoteHardwareVolumeInterceptor()

    private var displayedContentId: String? {
        controller.pendingLaunch?.contentId ?? controller.state?.contentId
    }

    private var isTransitioningPlayback: Bool {
        if controller.pendingLaunch != nil { return true }
        guard let state = controller.state else { return false }
        return state.isLoading && !state.isPlaying && state.duration <= 0
    }

    private var artworkMatchesDisplayedContent: Bool {
        if controller.pendingLaunch?.isNextEpisode == true { return true }
        guard let displayedContentId, !displayedContentId.isEmpty else { return false }
        return artwork.artworkContentId == displayedContentId
    }

    private var backgroundArtworkSlot: SiloControlArtworkSlot? {
        if let pending = controller.pendingLaunch {
            if let slot = pending.backdropSlot ?? pending.posterSlot { return slot }
            return artworkMatchesDisplayedContent ? (artwork.backdropSlot ?? artwork.posterSlot) : nil
        }
        return artworkMatchesDisplayedContent ? (artwork.backdropSlot ?? artwork.posterSlot) : nil
    }

    private var foregroundPosterSlot: SiloControlArtworkSlot? {
        if let pending = controller.pendingLaunch {
            if let slot = pending.posterSlot ?? pending.backdropSlot { return slot }
            return artworkMatchesDisplayedContent ? (artwork.posterSlot ?? artwork.backdropSlot) : nil
        }
        return artworkMatchesDisplayedContent ? (artwork.posterSlot ?? artwork.backdropSlot) : nil
    }

    private var foregroundPosterAspectRatio: CGFloat {
        if let pending = controller.pendingLaunch {
            if let ratio = pending.posterAspectRatio { return CGFloat(ratio) }
            if pending.posterSlot == nil, pending.backdropSlot != nil { return 16.0 / 9.0 }
            if artworkMatchesDisplayedContent { return CGFloat(artwork.posterAspectRatio) }
            return 2.0 / 3.0
        }
        return CGFloat(artwork.posterAspectRatio)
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
        .onDisappear { volumeButtons.stop() }
        .onChange(of: scenePhase) { updateVolumeInterception() }
        .onChange(of: hasActivePlayback) { updateVolumeInterception() }
        .onChange(of: controller.volumeIsMuteOnly) { updateVolumeInterception() }
        .task(id: displayedContentId) {
            await artwork.resolve(
                contentId: displayedContentId,
                keepPreviousWhileLoading: controller.pendingLaunch?.isNextEpisode == true
            )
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
        if scenePhase == .active, hasActivePlayback, !controller.volumeIsMuteOnly {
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
                targetName: controller.engagedTargetName,
                posterURL: foregroundPosterSlot?.url,
                hidesPosterSpoiler: foregroundPosterSlot?.hidesSpoiler(with: spoilers.settings) == true,
                posterAspectRatio: foregroundPosterAspectRatio,
                errorMessage: controller.errorMessage,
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
            Text(.castRemoteConnectedTo(controller.activeTarget?.name ?? "Silo TV"))
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
            Text(.castRemoteIdleHint)
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(Color.siloSecondaryText)
        }
        .padding(32)
    }

    private var reconnectingView: some View {
        VStack(spacing: 18) {
            ProgressView()
            Text(.remoteReconnectingTo(controller.lastTarget?.name ?? "Silo TV"))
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
                Text(error)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloOnSurface)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.siloError.opacity(0.9)))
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
                Text(.castRemoteConnectingTo(controller.activeTarget?.name ?? "Silo TV"))
                    .font(.headline)
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
        .padding(24)
    }
}

/// Pure presentational now-playing layout — no controller dependency, so it
/// previews with mock `SiloControlPlaybackState`.
private struct RemoteNowPlayingContent: View {
    let state: SiloControlPlaybackState?
    var pendingLaunch: SiloControlPendingLaunch? = nil
    let clock: RemotePlaybackClock
    let targetName: String?
    let posterURL: String?
    var hidesPosterSpoiler: Bool = false
    var posterAspectRatio: CGFloat = 2.0 / 3.0
    var errorMessage: String? = nil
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
    @State private var scrubPreview: Double?
    @State private var scrubSettleTask: Task<Void, Never>?

    /// True while connecting, handing off, or loading the first frame of a
    /// newly chosen item on the TV.
    private var isTransitioning: Bool {
        if pendingLaunch != nil { return true }
        guard let state else { return true }
        return state.isLoading && !state.isPlaying && state.duration <= 0
    }

    private var activeContentId: String? {
        pendingLaunch?.contentId ?? state?.contentId
    }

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
            if Self.splits(proxy.size) {
                splitLayout
            } else {
                stackedLayout
            }
        }
        .animation(transitionAnimation, value: isTransitioning)
        .animation(transitionAnimation, value: activeContentId)
    }

    /// A wide, short iPhone window (the iPhone Duo's open display) puts
    /// what's playing beside the controls instead of stacking them in its
    /// height. iPad keeps the stacked remote.
    static func splits(_ size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone
            && size.width >= 700 && size.width >= size.height * 1.2
    }

    private var stackedLayout: some View {
        VStack(spacing: 0) {
            artwork
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 12)
            titleBlock
            playingOnPill.padding(.top, 10)
            scrubber.padding(.top, 24)
            transport.padding(.top, 20)
            volumeRow.padding(.top, 20)
            secondaryControls.padding(.top, 20)
            errorRow
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    private var splitLayout: some View {
        HStack(spacing: 48) {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                artwork
                titleBlock.padding(.top, 20)
                playingOnPill.padding(.top, 10)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            // Controls sit at the bottom, within reach of the thumbs.
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                scrubber
                transport.padding(.top, 32)
                volumeRow.padding(.top, 32)
                secondaryControls.padding(.top, 32)
                errorRow
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 32)
        .padding(.top, 16)
        .padding(.bottom, 24)
    }

    @ViewBuilder
    private var errorRow: some View {
        if let error = displayedError, !error.isEmpty {
            errorBanner(error).padding(.top, 12)
        }
    }

    private var artwork: some View {
        let aspectRatio: CGFloat = (posterURL?.isEmpty == false) ? posterAspectRatio : (2.0 / 3.0)
        return ZStack {
            Group {
                if let posterURL, !posterURL.isEmpty {
                    AsyncImageView(url: posterURL, contentMode: .fill)
                        .episodeSpoilerBlur(hidesPosterSpoiler)
                } else {
                    Rectangle()
                        .fill(Color.siloSurfaceElevated)
                        .overlay {
                            Image(systemName: isTransitioning ? "appletvremote.gen4" : "tv")
                                .font(.system(size: 36, weight: .medium))
                                .foregroundStyle(isTransitioning ? Color.siloPrimary : Color.siloSecondaryText)
                                .modifier(RemoteSymbolPulseModifier(isActive: isTransitioning && !reduceMotion))
                        }
                }
            }
            .id(posterURL ?? activeContentId ?? "placeholder")
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .scaleEffect(isTransitioning && !reduceMotion ? 0.97 : 1.0)
        .shadow(color: .black.opacity(0.4), radius: 18, y: 8)
        .frame(maxHeight: 300)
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

    private var titleBlock: some View {
        VStack(spacing: 4) {
            displayTitleText
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .foregroundStyle(Color.siloOnSurface)
                .contentTransition(.opacity)
            if let subtitle = displaySubtitle {
                Text(verbatim: subtitle)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .foregroundStyle(Color.siloSecondaryText)
                    .contentTransition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var playingOnPill: some View {
        if isTransitioning {
            HStack(spacing: 7) {
                Image(systemName: "appletvremote.gen4")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.siloPrimary)
                    .modifier(RemoteSymbolPulseModifier(isActive: !reduceMotion))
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
        .onChange(of: activeContentId) { _, _ in
            scrubSettleTask?.cancel()
            scrubPreview = nil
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
        onSeek(RelativeSeek.target(
            current: clock.displayTime(),
            pending: nil,
            delta: direction == .backward ? -seconds : seconds,
            duration: duration
        ))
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

            Button {
                skip(.backward)
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: skipIntervals.backward))
                    .font(.system(size: 30, weight: .regular))
            }
            .opacity(isTransitioning ? 0.32 : 1.0)
            .disabled(isTransitioning)
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: skipIntervals.backward))

            Button {
                onTogglePlayPause()
            } label: {
                ZStack {
                    if isTransitioning {
                        SiloControlPulseHalo(diameter: 64, color: .siloOnSurface)
                            .transition(.opacity)
                    }
                    Circle()
                        .fill(Color.siloOnSurface)
                        .frame(width: 64, height: 64)
                    if isLoadingOrBuffering {
                        SiloControlLoadingRing(
                            diameter: 28,
                            lineWidth: 3.2,
                            color: Color.siloBackground,
                            trackColor: Color.siloBackground.opacity(0.18)
                        )
                        .transition(.opacity)
                    } else {
                        Image(systemName: clock.isPlaying() ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(Color.siloBackground)
                            .contentTransition(.symbolEffect(.replace))
                            .transition(.opacity)
                    }
                }
                .frame(width: 74, height: 74)
            }
            .buttonStyle(RemoteCenterTransportButtonStyle())
            .disabled(isTransitioning)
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
            .opacity(isTransitioning ? 0.32 : 1.0)
            .disabled(isTransitioning)
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: skipIntervals.forward))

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

    @ViewBuilder
    private var volumeRow: some View {
        Group {
            if volumeIsMuteOnly {
                muteToggle
            } else {
                volumeSlider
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

    private var volumeSlider: some View {
        HStack(spacing: 14) {
            Button { onSetMuted(!isMuted) } label: {
                Image(systemName: isMuted || volumeLevel <= 0.001
                      ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 28)
            }
            .accessibilityLabel(isMuted ? Text(.castRemoteUnmute) : Text(.castRemoteMute))

            Slider(
                value: Binding(
                    get: { isMuted ? 0 : volumeLevel },
                    set: { onSetVolume($0) }
                ),
                in: 0...1
            )
            .tint(Color.siloOnSurface)
            .accessibilityLabel(Text(.remoteVolume))
            .accessibilityValue(Text(.remoteVolumePercent(LocaleFormat.integer(Int((isMuted ? 0 : volumeLevel) * 100)))))

            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 28)
                .foregroundStyle(Color.siloOnSurface.opacity(0.55))
        }
        .frame(maxWidth: 280)
        .foregroundStyle(Color.siloOnSurface)
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var secondaryControls: some View {
        if let state {
            RemoteOptionMenus(model: RemoteMenuModel(state: state, supportsPlaybackSpeed: supportsPlaybackSpeed),
                              onCommand: onCommand)
                .equatable()
                .opacity(isTransitioning ? 0.35 : 1.0)
                .disabled(isTransitioning)
        } else {
            // Reserve height during an initial launch so the layout stays
            // anchored when menus appear after playback starts.
            Color.clear
                .frame(height: 44)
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
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.siloError.opacity(0.9)))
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

    private let speedOptions: [Double] = [0.75, 1.0, 1.25, 1.5, 2.0]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if !model.qualityOptions.isEmpty { qualityMenu }
            if !model.audioTracks.isEmpty { audioMenu }
            // Subtitle delay and position stay on the TV's own player menu;
            // from the couch the remote only switches the language.
            if !model.subtitleTracks.isEmpty { subtitleMenu }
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
                    Label(speedLabel(speed), systemImage: abs(model.playbackSpeed - speed) < 0.01 ? "checkmark" : "speedometer")
                }
            }
        } label: { RemoteChipLabel(systemImage: "speedometer", caption: .playerSettingsSpeed) }
        .accessibilityValue(speedLabel(model.playbackSpeed))
    }

    private func speedLabel(_ speed: Double) -> String {
        LocaleFormat.localized("\(speed)") + "×"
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
            Text(caption)
                .font(.caption2)
        }
        .foregroundStyle(Color.siloOnSurface.opacity(0.9))
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

private struct RemoteSymbolPulseModifier: ViewModifier {
    let isActive: Bool

    func body(content: Content) -> some View {
        if isActive {
            content.symbolEffect(.pulse.wholeSymbol, options: .repeating)
        } else {
            content
        }
    }
}

/// Keeps the center Play/Pause/Loading button crisp instead of letting
/// `.plain` + `.disabled` wash the white circle out to gray while loading,
/// and gives live presses a subtle tactile scale.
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
