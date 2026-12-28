#if os(iOS)
import SwiftUI

/// Reserve enough room for the film next to a track or settings list. Compact
/// height is expected on landscape phones, so use the actual available width.
enum MobilePlayerInspectorLayout {
    static let drawerWidth: CGFloat = 336
    static let drawerInset: CGFloat = 12

    static func usesTrailingDrawer(windowSize: CGSize, isTabletop: Bool) -> Bool {
        !isTabletop && windowSize.width >= 560 && windowSize.width > windowSize.height
    }
}

/// Space the controls take from the bottom of the picture. The default
/// subtitle position can clear it without moving authored cues.
struct MobilePlayerBottomInsetKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The controls know which part of the picture a menu leaves visible.
/// When they unmount, the player owns the whole picture again.
enum MobileSpinnerPlacement: PreferenceKey {
    case picture, playButton, besideDrawer, aboveSheet

    static var defaultValue: Self { .picture }
    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        if next != .picture { value = next }
    }
}

private enum PlayerSheet: Identifiable {
    case audio, subtitles, catchUp, playback
    var id: Self { self }
}

struct MobilePlayerControls: View {
    let viewModel: PlayerViewModel
    /// The player's loading spinner is up; it takes the play/pause button's
    /// place while the controls show.
    let showsLoadingSpinner: Bool
    @Binding var showsRemainingTime: Bool
    @Binding var showsStats: Bool
    let onDismiss: () -> Void
    let onLockTouches: () -> Void

    @State private var activeSheet: PlayerSheet?
    @State private var tracksDetent: PresentationDetent = .medium
    @State private var tracksNestedSheetCovers = false
    @State private var pictureInPicture = PictureInPictureCoordinator.shared
    @State private var orientationCoordinator = PlayerOrientationCoordinator.shared
    /// Height of the time row, scrubber and action row while the controls
    /// show, so the skip pill can sit clear of them; 0 until first measured.
    @State private var bottomStackHeight: CGFloat = 0
    @State private var containerSize: CGSize = .zero
    /// Bottom edge of the top strip in this view's space. The portrait strip
    /// wraps onto a second row, so the stats overlay reads it rather than
    /// assuming one row of buttons. Kept after the controls hide, so the
    /// stats don't jump when the strip fades.
    @State private var topStripBottom: CGFloat = 0
    private static let coordinateSpace = "mobilePlayerControls"
    @Environment(\.playerTabletopLayout) private var tabletopLayout
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale

    /// Tabletop keeps the lower control deck permanently visible below the
    /// fold crease instead of auto-hiding into a blank black bottom half.
    private var controlsAreVisible: Bool {
        viewModel.showControls || tabletopLayout != nil
    }

    private var usesTrailingInspectorDrawer: Bool {
        MobilePlayerInspectorLayout.usesTrailingDrawer(
            windowSize: containerSize,
            isTabletop: tabletopLayout != nil
        )
    }

    private var showsCenterControls: Bool {
        controlsAreVisible && activeSheet == nil
    }

    private var spinnerPlacement: MobileSpinnerPlacement {
        if showsCenterControls { return .playButton }
        guard activeSheet != nil else { return .picture }
        return usesTrailingInspectorDrawer ? .besideDrawer : .aboveSheet
    }

    /// Presents a system modal sheet only when not using the trailing glass
    /// inspector drawer.
    private var modalSheetBinding: Binding<PlayerSheet?> {
        Binding(
            get: { usesTrailingInspectorDrawer ? nil : activeSheet },
            set: { newValue in
                if !usesTrailingInspectorDrawer {
                    activeSheet = newValue
                }
            }
        )
    }

    var body: some View {
        // NOTE: the .sheet modifier MUST live outside the `showControls` gate.
        // If it's attached to a view that only exists while controls are
        // visible, the auto-hide tears down the sheet's host and dismisses
        // the sheet mid-interaction — then re-presents it when controls come
        // back, because @State activeSheet survives the rebuild.
        ZStack {
            if showsCenterControls {
                // GeometryReader pins the control stack to the player's own
                // bounds. The bars are siblings of the shared player notice in
                // `PlayerView`'s ZStack; inside the player's `.fullScreenCover`
                // a too-wide bar would otherwise stretch that shared layer past
                // the screen and drag the notice off both edges in portrait.
                // Clamping the stack to `proxy.size` keeps every overlay inside
                // the visible frame regardless of how wide a bar wants to be.
                GeometryReader { proxy in
                    // In the tabletop posture the controls take the pane
                    // below the fold, clear of the video above it.
                    let paneTop = tabletopControlsTop(in: proxy)
                    let pane = CGSize(width: proxy.size.width, height: proxy.size.height - paneTop)
                    let statusColumn = StatusColumnLayout(safeArea: proxy.safeAreaInsets)
                    // Set while the Duo stands as a tent: its camera is at the
                    // bottom of this side and nothing is above it.
                    let bottomCameraColumn = verticalSizeClass == .compact
                        && statusColumn?.hasCameraAtBottom(in: layoutDirection) == true ? statusColumn : nil
                    // The open display has no camera, and the player hides the
                    // clock, so its status column is empty as well.
                    let topCornerIsFree = horizontalSizeClass == .regular || bottomCameraColumn != nil
                    let isTabletop = tabletopLayout != nil
                    let shortDeck = isTabletop && pane.height < 280
                    ZStack {
                        if isTabletop {
                            UnevenRoundedRectangle(
                                topLeadingRadius: 24,
                                bottomLeadingRadius: 0,
                                bottomTrailingRadius: 0,
                                topTrailingRadius: 24,
                                style: .continuous
                            )
                            .fill(Color(white: 0.08))
                            .overlay(alignment: .top) {
                                Rectangle()
                                    .fill(Color.white.opacity(0.10))
                                    .frame(height: 0.75)
                                    .padding(.horizontal, 18)
                            }
                            .ignoresSafeArea(edges: .bottom)
                        } else {
                            Color.black.opacity(viewModel.showsScrubPreview ? 0.55 : 0.4)
                                .ignoresSafeArea()
                                .onTapGesture { viewModel.toggleControls() }
                        }

                        // Stay centred as captions and time labels change. Only a
                        // very short tabletop pane needs to clear the timeline
                        // touch strip (two 48 pt rows plus the bottom padding).
                        centerCluster
                            .opacity(recedingOpacity)
                            .offset(y: shortDeck ? min(0, pane.height / 2 - 100 - Self.playButtonSize / 2) : 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea(edges: isTabletop ? [] : .all)

                        VStack(spacing: 0) {
                            topStrip(compact: pane.width < 360)
                                .padding(.horizontal)
                                .ignoresSafeArea(
                                    .container, edges: topCornerIsFree ? statusColumn?.edgeSet ?? [] : []
                                )
                                .opacity(recedingOpacity)
                                .onGeometryChange(for: CGFloat.self) { proxy in
                                    proxy.frame(in: .named(Self.coordinateSpace)).maxY
                                } action: { topStripBottom = $0 }
                            Spacer(minLength: 0)
                            MobilePlayerTimeline(
                                viewModel: viewModel,
                                showsRemainingTime: $showsRemainingTime,
                                cameraColumn: bottomCameraColumn,
                                open: { sheet in
                                    // It opens on what fits this moment.
                                    if sheet == .catchUp { viewModel.companion.open() }
                                    activeSheet = sheet
                                },
                                openRooms: roomsAction
                            )
                            // The Duo's status indicators occupy the top of one
                            // side. The timeline and its buttons can use the
                            // width below them, including the scrub touch area.
                            .padding(.horizontal)
                            .ignoresSafeArea(.container, edges: statusColumn?.edgeSet ?? [])
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomStackHeight = $0 }
                            .preference(key: MobilePlayerBottomInsetKey.self, value: captionInset(in: proxy))
                        }
                        .padding(.top, shortDeck ? 4 : 16)
                        // Hug the bottom: the safe-area inset already keeps
                        // the action row clear of the home indicator, so only
                        // a hairline of extra breathing room is needed.
                        .padding(.bottom, shortDeck ? 4 : (isTabletop ? 10 : 2))
                        .frame(width: pane.width, height: pane.height)
                    }
                    .padding(.top, paneTop)
                    .animation(.easeOut(duration: 0.18), value: viewModel.showsScrubPreview)
                }
                .transition(.opacity)
            }
            if activeSheet == nil {
                skipPill
            }
            if showsStats, activeSheet == nil {
                MobilePlaybackStatsOverlay(
                    stats: viewModel.playbackStats,
                    // The tabletop strip sits below the fold, clear of
                    // the video the stats annotate.
                    topInset: tabletopLayout == nil
                        ? MobilePlaybackStatsOverlay.topInset(belowStripEndingAt: topStripBottom)
                        : MobilePlaybackStatsOverlay.defaultTopInset
                )
                    .transition(.opacity)
            }
            if usesTrailingInspectorDrawer, let sheet = activeSheet {
                // Fades in place. Sliding with the drawer would sweep its
                // straight edge across the picture.
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { activeSheet = nil }
                    .transition(.opacity)
                    .zIndex(19)
                trailingInspectorDrawer(for: sheet)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preference(key: MobileSpinnerPlacement.self, value: spinnerPlacement)
        .coordinateSpace(name: Self.coordinateSpace)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        // Tap-to-toggle and auto-hide flip `showControls` without an
        // animation of their own; fade every control in and out together.
        .animation(.easeOut(duration: 0.18), value: controlsAreVisible)
        .animation(.easeOut(duration: 0.18), value: showsStats)
        .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.88), value: activeSheet)
        // Fades in, and out when its timer runs out. Tap takes it down at once
        // (see `PlayerViewModel.activateIntroSkipPrompt` and `skipCurrentSegment`).
        .animation(.easeOut(duration: 0.2), value: viewModel.skipPill?.segment)
        .sheet(item: modalSheetBinding) { sheet in
            menuContent(for: sheet)
        }
        // Another file, a move back or lost access closes it from inside.
        .onChange(of: viewModel.companion.isOpen) { _, isOpen in
            if !isOpen, activeSheet == .catchUp { activeSheet = nil }
        }
        .onChange(of: activeSheet) { _, newValue in
            if newValue != .catchUp { viewModel.companion.close() }
            // Keep controls pinned while a sheet or drawer is up, and restart
            // auto-hide once it closes (unless tabletop keeps the deck pinned).
            viewModel.keepsControlsPinned = newValue != nil || tabletopLayout != nil
            if newValue != nil {
                // Opening a menu with a second finger removes the drag target.
                if viewModel.showsScrubPreview { viewModel.cancelScrub() }
                viewModel.pinControlsVisible()
            } else {
                if tabletopLayout == nil {
                    viewModel.resumeAutoHide()
                }
                tracksDetent = .medium
                tracksNestedSheetCovers = false
            }
        }
        .onChange(of: tabletopLayout != nil, initial: true) { wasTabletop, isTabletop in
            viewModel.keepsControlsPinned = isTabletop || activeSheet != nil
            if isTabletop {
                viewModel.pinControlsVisible()
            } else if wasTabletop, activeSheet == nil {
                viewModel.resumeAutoHide()
            }
        }
        // Initial too: controls that mount again say whether their sheet
        // came back with them.
        .onChange(of: sheetCoversPlayer, initial: true) { _, covers in
            viewModel.playerSheetCoversPlayer(covers)
        }
        .onDisappear {
            // Unmounting controls (e.g. when Next Up replaces the overlay
            // while an inspector is open) discards local sheet state; clear
            // the view model pin so Keep Watching restores auto-hide.
            viewModel.keepsControlsPinned = false
            viewModel.playerSheetCoversPlayer(false)
            viewModel.companion.close()
        }
    }

    @ViewBuilder
    private func menuContent(for sheet: PlayerSheet) -> some View {
        switch sheet {
        case .audio, .subtitles:
            TrackSelectionSheet(
                viewModel: viewModel,
                scope: sheet == .audio ? .audio : .subtitles,
                nestedSheetCoversPlayer: $tracksNestedSheetCovers,
                onDismiss: { activeSheet = nil }
            )
            .presentationDetents([.medium, .large], selection: $tracksDetent)
            .presentationDragIndicator(.visible)
        case .catchUp:
            PhoneCompanionPanel(
                companion: viewModel.companion,
                canSeek: viewModel.canRequestSeek,
                onPlay: { seconds in
                    activeSheet = nil
                    viewModel.playFromCompanion(at: seconds)
                },
                onClose: { activeSheet = nil }
            )
            // A sheet's grabber takes the space above the tabs.
            .padding(.top, usesTrailingInspectorDrawer ? 0 : 12)
            .presentationDetents([.medium, .large], selection: $tracksDetent)
            .presentationDragIndicator(.visible)
        case .playback:
            PlayerSettingsSheet(
                viewModel: viewModel,
                sleepTimer: viewModel.sleepTimer,
                statsOverlayVisible: Binding(
                    get: { showsStats },
                    set: { enabled in
                        showsStats = enabled
                        if enabled { activeSheet = nil }
                    }
                ),
                onDismiss: { activeSheet = nil },
                onRotate: showsRotationControls ? rotatePlayer : nil,
                onLockTouches: onLockTouches
            )
            .presentationDetents([.large])
        }
    }

    private func rotatePlayer() {
        activeSheet = nil
        orientationCoordinator.togglePlayerOrientation()
    }

    private func trailingInspectorDrawer(for sheet: PlayerSheet) -> some View {
        menuContent(for: sheet)
            .scrollContentBackground(.hidden)
            .preferredColorScheme(.dark)
            .frame(width: MobilePlayerInspectorLayout.drawerWidth)
            .frame(maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
            .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous), tint: .black.opacity(0.38))
            .overlay(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.45), radius: 26, x: -8, y: 0)
            .padding(.trailing, MobilePlayerInspectorLayout.drawerInset)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// Top strip, center cluster and action row fade out of the way while
    /// the user is scrubbing so the preview bubble owns the screen. A skip
    /// tap isn't a scrub and leaves them be.
    private var recedingOpacity: Double {
        viewModel.showsScrubPreview ? 0.12 : 1
    }

    // MARK: - Top strip

    private func topStrip(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                closeButton
                if !compact { titleBlock }
                Spacer(minLength: 0)
                if showsRotationControls { rotationLock }
                if !compact { externalPlaybackControls }
            }
            if compact {
                HStack(spacing: 12) {
                    titleBlock
                    Spacer(minLength: 12)
                    externalPlaybackControls
                }
            }
        }
    }

    /// Opens the rooms picker, for playback that other rooms can join.
    private var roomsAction: (() -> Void)? {
        guard viewModel.remoteSessionReady, SiloRemoteDevices.shared.isAvailable else { return nil }
        return {
            viewModel.pinControlsVisible()
            SiloRemotePickerPresenter.present(session: viewModel.currentRemoteSessionId) { viewModel.resumeAutoHide() }
        }
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            // On an AirPlay TV the title goes on, in the bar by the tab bar.
            Image(systemName: viewModel.isShownOnReceiver ? "chevron.down" : "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
        }
        .buttonStyle(MobilePlayerGlassButtonStyle())
        .accessibilityLabel(Text(viewModel.isShownOnReceiver
            ? LocalizedStringResource.audiobookPlayerMinimize : .playerControlsClosePlayer))
        .accessibilityIdentifier("player.close")
    }

    @ViewBuilder
    private var externalPlaybackControls: some View {
        if !viewModel.isWatchPartyPlayback, pictureInPicture.isSupported, pictureInPicture.hasSource {
            controlButton(
                systemName: pictureInPicture.isActive ? "pip.exit" : "pip.enter"
            ) {
                pictureInPicture.toggle()
            }
            // AVKit can report `possible == false` during the final active
            // transition; the user must still be able to stop PiP.
            .disabled(!pictureInPicture.isPossible && !pictureInPicture.isActive)
            .accessibilityLabel(Text(
                pictureInPicture.isActive
                    ? LocalizedStringResource.playerControlsStopPictureInPicture
                    : .playerControlsStartPictureInPicture
            ))
        }

        if !viewModel.isWatchPartyPlayback, viewModel.supportsExternalPlayback {
            AirPlayRoutePicker { isPresentingRoutes in
                // The route sheet is a UIKit presentation the auto-hide
                // timer knows nothing about; pin the controls so it can't
                // dismantle the picker mid-selection.
                if isPresentingRoutes {
                    viewModel.pinControlsVisible()
                } else {
                    viewModel.resumeAutoHide()
                }
            }
            .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
            .siloPlayerGlass(in: Circle(), interactive: true)
        }
    }

    /// iPad multitasking and the open Duo display manage their own rotation.
    private var showsRotationControls: Bool {
        UIDevice.current.userInterfaceIdiom == .phone
            && (horizontalSizeClass == .compact || verticalSizeClass == .compact)
            && tabletopLayout == nil
    }

    /// Where the controls start: the top of the player, or just below the
    /// fold in the iPhone Duo's tabletop posture.
    private func tabletopControlsTop(in proxy: GeometryProxy) -> CGFloat {
        guard let tabletopLayout else { return 0 }
        let top = tabletopLayout.controlsMinY - proxy.frame(in: .global).minY
        return min(max(top, 0), proxy.size.height)
    }

    private var rotationLock: some View {
        let locked = orientationCoordinator.isRotationLocked
        return controlButton(
            systemName: locked ? "lock.rotation" : "lock.rotation.open",
            tint: locked ? Color.white.opacity(0.22) : nil
        ) {
            orientationCoordinator.toggleRotationLock()
            viewModel.resumeAutoHide()
        }
        .overlay {
            if locked {
                Circle().strokeBorder(.white, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .accessibilityLabel(Text(locked
            ? LocalizedStringResource.playerOrientationUnlock
            : .playerOrientationLock))
        .accessibilityValue(Text(locked
            ? LocalizedStringResource.playerOrientationLocked
            : .playerOrientationUnlocked))
        .accessibilityHint(Text(locked
            ? LocalizedStringResource.playerOrientationUnlockHint
            : .playerOrientationLockHint))
        .accessibilityIdentifier("player.rotation-lock")
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 1) {
            if let eyebrow = titleEyebrow {
                Text(eyebrow)
                    .font(.caption2.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Text(heroTitle)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .shadow(color: .black.opacity(0.5), radius: 6, y: 1)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .layoutPriority(-1)
    }

    /// "SEVERANCE · S2:E4"-style context line. Series title + episode tag
    /// for episodes, release year for movies, nothing when metadata hasn't
    /// resolved yet. The series title is server data and uppercases without
    /// a locale; the episode tag comes from the catalog and uppercases in
    /// the app's language.
    private var titleEyebrow: String? {
        let metadata = viewModel.metadata
        var parts: [String] = []
        if let series = metadata.seriesTitle, !series.isEmpty {
            parts.append(series.uppercased())
        }
        if let tag = metadata.episodeTag, !tag.isEmpty {
            parts.append(tag.uppercased(with: locale))
        }
        if parts.isEmpty, let year = metadata.year {
            parts.append(LocaleFormat.integer(year, locale: locale))
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    private var heroTitle: String {
        let primary = viewModel.metadata.primaryTitle
        return primary.isEmpty ? viewModel.title : primary
    }

    // MARK: - Center

    private var centerCluster: some View {
        MobilePlayerCenterCluster(
            isPlaying: viewModel.isPlaying,
            showsLoadingSpinner: showsLoadingSpinner,
            skipIntervals: viewModel.skipIntervals,
            canSkipBackward: viewModel.canRequestSeek,
            canSkipForward: viewModel.canRequestSeek,
            canPlayPause: viewModel.canRequestPlayPause,
            skipBackward: { viewModel.skipBackward() },
            togglePlayPause: { viewModel.togglePlayPause() },
            skipForward: { viewModel.skipForward() }
        )
    }

    static let playButtonSize: CGFloat = 64
    static let skipButtonSize: CGFloat = 52

    // MARK: - Skip pills

    /// The skip pill: "Skip Intro", "Skip Recap" or "Skip Credits" for `ask`,
    /// and a small "Intro skipped" caption over "Watch Intro" for `always`'s
    /// undo. The same state machine and copy as the TV, web and Android pills,
    /// with pointer rules: a tap is Select, and a tap elsewhere is not a
    /// dismissal. The untimed pill that returns with the controls draws no
    /// fill.
    @ViewBuilder
    private var skipPill: some View {
        if let pill = viewModel.skipPill {
            // The untimed pill stays hidden while the viewer drags the
            // scrubber, where it would sit over the scrub preview.
            let hidesForScrub = !pill.isTimed && viewModel.showsScrubPreview
            VStack(alignment: .trailing, spacing: 4) {
                Spacer()
                if let caption = pill.caption {
                    Text(caption)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                        .padding(.trailing, 12)
                        .accessibilityHidden(true)
                }
                Button {
                    if pill.segment == .intro {
                        viewModel.activateIntroSkipPrompt()
                    } else {
                        viewModel.skipCurrentSegment()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: pill.kind == .skip ? "forward.end.fill" : "arrow.counterclockwise")
                        Text(pill.actionTitle)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: SiloTheme.topBarIconHitSize)
                }
                .buttonStyle(MobilePlayerPillButtonStyle(pill: pill.countdown))
                .accessibilityLabel(pill.accessibilityLabel)
                .accessibilityIdentifier("player.skip-segment")
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24)
            // Keep a timed action at the same location when the viewer taps
            // to show the controls, even while its countdown is running.
            .padding(.bottom, skipPillBottomInset)
            .opacity(hidesForScrub ? 0 : 1)
            .allowsHitTesting(!hidesForScrub)
            .accessibilityHidden(hidesForScrub)
            .animation(.easeOut(duration: 0.2), value: controlsAreVisible)
            .transition(.opacity)
        }
    }

    private func captionInset(in proxy: GeometryProxy) -> CGFloat {
        guard tabletopLayout == nil, bottomStackHeight > 0 else { return 0 }
        let insets = proxy.safeAreaInsets
        let height = proxy.size.height + insets.top + insets.bottom
        let timeline = bottomStackHeight + insets.bottom + 2
        // On short displays two lines of text between Play and the clocks
        // would sit behind Play. Use the space above the transport instead.
        let gap = (height - Self.playButtonSize) / 2 - timeline
        return gap < 56 ? (height + Self.playButtonSize) / 2 : timeline
    }

    /// Keep the skip action clear of the full timeline touch target, even
    /// before geometry reports the actual row heights.
    private var skipPillBottomInset: CGFloat {
        let baseBottomPadding: CGFloat = tabletopLayout != nil ? 10 : 2
        return max(bottomStackHeight, 140) + baseBottomPadding + 8
    }

    // MARK: - Helpers

    private func controlButton(
        systemName: String, tint: Color? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
        }
        .buttonStyle(MobilePlayerGlassButtonStyle(tint: tint))
    }

    // MARK: - Sheet identifier

    /// A full-height sheet covers the top of the player, where the buffering
    /// pill and notices show; the tracks sheet at half height does not. In
    /// a compact height every sheet is full height, and a sheet the tracks
    /// sheet opens can cover the player on its own.
    private var sheetCoversPlayer: Bool {
        if usesTrailingInspectorDrawer {
            return tracksNestedSheetCovers
        }
        return switch activeSheet {
        case .playback: true
        case .audio, .subtitles, .catchUp: tracksDetent == .large || verticalSizeClass == .compact || tracksNestedSheetCovers
        case nil: false
        }
    }
}

/// Play/pause is the largest control, flanked by smaller skips — the
/// same 64/52pt hierarchy and 48pt spacing as the Android phone player.
struct MobilePlayerCenterCluster: View {
    let isPlaying: Bool
    var showsLoadingSpinner = false
    let skipIntervals: SeekIntervalPair
    let canSkipBackward: Bool
    let canSkipForward: Bool
    let canPlayPause: Bool
    let skipBackward: () -> Void
    let togglePlayPause: () -> Void
    let skipForward: () -> Void

    var body: some View {
        HStack(spacing: 48) {
            skipButton(.backward, action: skipBackward)
                .accessibilityIdentifier("player.skip-back")
                .disabled(!canSkipBackward)

            // Still play/pause while it shows the spinner.
            Button(action: togglePlayPause) {
                Group {
                    if showsLoadingSpinner {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.black.opacity(0.85))
                            .scaleEffect(1.4)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.black.opacity(0.85))
                            // play.fill reads left-heavy inside a circle;
                            // nudge it toward the optical center.
                            .offset(x: isPlaying ? 0 : 2)
                    }
                }
                .frame(width: MobilePlayerControls.playButtonSize, height: MobilePlayerControls.playButtonSize)
            }
            .buttonStyle(MobilePlayerGlassButtonStyle(tint: .white.opacity(0.9), size: MobilePlayerControls.playButtonSize))
            .accessibilityLabel(Text(isPlaying
                ? LocalizedStringResource.playerControlsPause
                : .playerControlsPlay))
            .accessibilityValue(showsLoadingSpinner ? Text(.commonLoading) : Text(verbatim: ""))
            .accessibilityIdentifier("player.play-pause")
            .disabled(!canPlayPause)

            skipButton(.forward, action: skipForward)
                .accessibilityIdentifier("player.skip-forward")
                .disabled(!canSkipForward)
        }
        .mediaLayoutDirection()
    }

    private func skipButton(_ direction: SeekDirection, action: @escaping () -> Void) -> some View {
        let seconds = skipIntervals[direction]
        return Button(action: action) {
            Image(systemName: SeekIntervalLabel.symbolName(direction, seconds: seconds))
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: MobilePlayerControls.skipButtonSize, height: MobilePlayerControls.skipButtonSize)
        }
        .buttonStyle(MobilePlayerGlassButtonStyle(size: MobilePlayerControls.skipButtonSize))
        .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(direction, seconds: seconds))
    }
}

/// The clocks stay above the ends of the track, independent of the menu widths.
struct MobilePlayerTimeline: View {
    let viewModel: PlayerViewModel
    @Binding var showsRemainingTime: Bool
    /// The side column with the camera beside the buttons, which stay out of
    /// it. The track runs above the camera, across the column.
    private let cameraColumn: StatusColumnLayout?
    /// Opens a menu from the pills under the track. Nil without them, as in
    /// the live player, which has pills of its own.
    private let open: ((PlayerSheet) -> Void)?
    private let openRooms: (() -> Void)?
    /// Set only while a finger drags the scrub bar. Skip buttons and
    /// hold-seek also set `isScrubbing`, but they shouldn't play chapter ticks
    /// or change scrub speed.
    @GestureState private var scrubDrag: MobileScrubDrag?
    @State private var ownsTimelineScrub = false
    @Environment(\.locale) private var locale

    init(viewModel: PlayerViewModel, showsRemainingTime: Binding<Bool>) {
        self.init(viewModel: viewModel, showsRemainingTime: showsRemainingTime, cameraColumn: nil, open: nil, openRooms: nil)
    }

    fileprivate init(
        viewModel: PlayerViewModel, showsRemainingTime: Binding<Bool>, cameraColumn: StatusColumnLayout?,
        open: ((PlayerSheet) -> Void)?, openRooms: (() -> Void)?
    ) {
        self.viewModel = viewModel
        _showsRemainingTime = showsRemainingTime
        self.cameraColumn = cameraColumn
        self.open = open
        self.openRooms = openRooms
    }

    /// The bubble grows upward from the top of the bar's touch strip.
    private static let scrubBubbleGap: CGFloat = 16
    /// Taller than the bubble ever gets; the bubble sits at its bottom.
    private static let scrubBubbleBoxHeight: CGFloat = 240

    var body: some View {
        VStack(spacing: 0) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                // Playback updates between ticks. Sample the current instant
                // with the playhead to keep the finish clock stable.
                let now = Date()
                ViewThatFits(in: .horizontal) {
                    timeRow(now: now, showsClock: true)
                    timeRow(now: now, showsClock: false)
                }
            }
            .opacity(viewModel.showsScrubPreview ? 0 : 1)
            .allowsHitTesting(!viewModel.showsScrubPreview)
            progressSlider
                .mediaLayoutDirection()
                .disabled(!viewModel.canBeginScrub)
                .opacity(viewModel.canBeginScrub ? 1 : 0.55)
                .onChange(of: viewModel.canBeginScrub) { _, allowed in
                    // Losing seek permission can cancel a drag without onEnded.
                    if !allowed { cancelPreview() }
                }
            if open != nil {
                ViewThatFits(in: .horizontal) {
                    actions(labeled: true)
                    actions(labeled: true, symbols: false)
                    actions(labeled: false)
                    actions(labeled: false, namesDevices: false)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .mediaLayoutDirection()
                .padding(cameraColumn?.edgeSet ?? [], cameraColumn?.width)
                .opacity(viewModel.showsScrubPreview ? 0.12 : 1)
            }
        }
        .onChange(of: scrubDrag == nil) { _, ended in
            if ended { cancelTimelineDrag() }
        }
        .onDisappear { cancelTimelineDrag() }
        .onAppear {
            // A provider may have been added since the last lookup. Even a
            // file with no tracks must be able to acquire subtitles.
            if open != nil, viewModel.subtitleTracks.isEmpty, viewModel.subtitleSearchVisible,
               !viewModel.subtitleSearchEnabled {
                viewModel.refreshSubtitleProviders()
            }
        }
    }

    private func timeRow(now: Date, showsClock: Bool) -> some View {
        let remaining = max(viewModel.duration - displayTime, 0)
        let time = showsRemainingTime
            ? "−" + PlayerTimeFormatter.formatHMS(remaining)
            : PlayerTimeFormatter.formatHMS(viewModel.duration)
        let text = showsClock ? PlayerEndTime.appending(
            to: time,
            now: now,
            remaining: remaining,
            speed: viewModel.nominalPlaybackSpeed,
            locale: locale,
            timeZone: playerClockZone(viewModel)
        ) : time

        return HStack(alignment: .bottom, spacing: 0) {
            Text(PlayerTimeFormatter.formatHMS(displayTime))
            Spacer(minLength: 8)
            if viewModel.sleepTimer.isActive {
                statusChip(
                    systemImage: "moon.zzz.fill",
                    text: PlayerTimeFormatter.formatCountdown(viewModel.sleepTimer.remainingSeconds)
                )
                Spacer(minLength: 8)
            }
            Button {
                showsRemainingTime.toggle()
                viewModel.resumeAutoHide()
            } label: {
                Text(text)
                    .frame(minWidth: 44, minHeight: 44, alignment: .bottomTrailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(showsRemainingTime
                ? LocalizedStringResource.playerProgressTimeRemaining
                : .playerProgressDuration))
            .accessibilityValue(text)
            .accessibilityHint(Text(.playerProgressToggleTimeHint))
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.white)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .mediaLayoutDirection()
    }

    private func actions(labeled: Bool, symbols: Bool = true, namesDevices: Bool = true) -> some View {
        HStack(spacing: 8) {
            if let openRooms {
                // It keeps its name when the others have only their symbols,
                // until large text leaves no room for it.
                Button(action: openRooms) {
                    HStack(spacing: 6) {
                        if symbols {
                            Image(systemName: SiloRemoteRoomsButton.symbol).font(.system(size: 15, weight: .medium))
                        }
                        if namesDevices {
                            Text(.remoteDevicesTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, namesDevices ? 14 : 0)
                }
                .buttonStyle(MobilePlayerGlassButtonStyle(size: 48))
                .accessibilityLabel(Text(.remoteDevicesTitle))
                .accessibilityIdentifier("player.remote-devices")
            }
            if viewModel.audioTracks.count > 1 {
                pill(.audio, title: .playerTracksAudio, icon: "speaker.wave.2", labeled: labeled, symbols: symbols)
            }
            if !viewModel.subtitleTracks.isEmpty || viewModel.subtitleSearchEnabled
                || SubtitleTranslateMenu.hasActionableSource(viewModel) {
                pill(.subtitles, title: .playerTracksSubtitles, icon: "captions.bubble", labeled: labeled, symbols: symbols)
            }
            if let companion = viewModel.companionButton {
                pill(.catchUp, title: companion.title, icon: companion.symbol, labeled: labeled, symbols: symbols)
            }
            pill(.playback, title: .playerHudPlayback, icon: "slider.horizontal.3", labeled: labeled, symbols: symbols)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func pill(
        _ menu: PlayerSheet, title: LocalizedStringResource, icon: String, labeled: Bool, symbols: Bool
    ) -> some View {
        let selected = menu == .subtitles && viewModel.selectedSubtitleId != nil
        return Button {
            open?(menu)
        } label: {
            HStack(spacing: 6) {
                if symbols { Image(systemName: icon).font(.system(size: 17, weight: .medium)) }
                if labeled { Text(title).font(.subheadline.weight(.semibold)).lineLimit(1) }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, labeled ? 14 : 0)
        }
        .buttonStyle(MobilePlayerGlassButtonStyle(tint: selected ? .white.opacity(0.2) : nil, size: 48))
        .overlay {
            if selected {
                Capsule().strokeBorder(.white, lineWidth: 1.5).allowsHitTesting(false)
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: currentTrackLabel(for: menu)))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("player.\(menu)")
    }

    private func currentTrackLabel(for menu: PlayerSheet) -> String {
        switch menu {
        case .audio:
            viewModel.audioTracks.first { $0.trackId == viewModel.selectedAudioId }?.singleLineLabel ?? ""
        case .subtitles:
            viewModel.subtitleTracks.first { $0.trackId == viewModel.selectedSubtitleId }?.singleLineLabel
                ?? AppLanguage.string(.playerTracksSubtitlesOff, locale: locale)
        case .catchUp, .playback:
            ""
        }
    }

    private func statusChip(systemImage: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 11, weight: .bold))
                .monospacedDigit()
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(.black.opacity(0.45)))
        .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
    }

    private var displayTime: Double {
        viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
    }

    // MARK: - Scrubber

    private var progressSlider: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let progress = viewModel.duration > 0
                ? min(max(displayTime / viewModel.duration, 0), 1)
                : 0
            // The playhead follows `isScrubbing`, so a skip moves it at once;
            // the taller bar and the bubble wait for a scrub the viewer drives.
            let showsPreview = viewModel.showsScrubPreview
            let barHeight: CGFloat = showsPreview ? 12 : 6

            ZStack(alignment: .leading) {
                // Base track
                Capsule()
                    .fill(Color.white.opacity(0.2))
                    .frame(height: barHeight)

                // Buffered range from Aether telemetry. Routes that cannot
                // report a comparable value leave the layer empty.
                if let buffered = bufferedFraction, buffered > progress {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: max(width * buffered, barHeight), height: barHeight)
                }

                // Chapter ticks. Rendered behind the fill so they're visible
                // in unplayed territory; the fill covers them over played
                // time, which matches Apple's native transport-bar behavior.
                if viewModel.duration > 0 && !viewModel.chapters.isEmpty {
                    ForEach(viewModel.chapters) { chapter in
                        let fraction = chapter.time / viewModel.duration
                        Capsule()
                            .fill(Color.white.opacity(0.6))
                            .frame(width: 2, height: barHeight + 5)
                            .offset(x: width * min(max(fraction, 0), 1) - 1)
                    }
                }

                // Played portion. The whole strip is a touch target.
                Capsule()
                    .fill(Color.white)
                    .frame(width: max(width * progress, barHeight), height: barHeight)
                    .shadow(color: .white.opacity(showsPreview ? 0.35 : 0), radius: 8)

                PlayerMarkerBands(
                    timeline: viewModel.markerTimeline,
                    duration: viewModel.duration,
                    width: width,
                    height: barHeight,
                    opacity: 0.45
                )

                // Where the channel is: the bar cannot be dragged past it.
                if let live = viewModel.liveChannelPosition, viewModel.duration > 0 {
                    Capsule()
                        .fill(Color.red)
                        .frame(width: 3, height: barHeight + 8)
                        .offset(x: width * min(max(live / viewModel.duration, 0), 1) - 1.5)
                        .accessibilityHidden(true)
                }

                if viewModel.canBeginScrub {
                    Circle()
                        .fill(.white)
                        .frame(width: 12, height: 12)
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        .offset(x: max(0, min(width - 12, width * progress - 6)))
                }
            }
            .frame(height: 48, alignment: .center)
            .animation(.snappy(duration: 0.22), value: showsPreview)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($scrubDrag) { value, drag, _ in
                        guard width > 0, viewModel.canBeginScrub else { return }
                        let startsDrag = drag == nil
                        var next = drag ?? MobileScrubDrag(startX: value.startLocation.x, width: width)
                        next.move(toX: value.location.x, heightAboveBar: -value.translation.height, width: width)
                        drag = next
                        // A new drag begins its own scrub even when a skip's
                        // seek is still pending: `beginScrub` cancels that
                        // seek so it can't land under the finger.
                        if startsDrag || !viewModel.isScrubbing {
                            viewModel.beginScrub(fraction: next.fraction)
                            ownsTimelineScrub = true
                        } else {
                            viewModel.updateScrub(fraction: next.fraction)
                        }
                    }
                    .onEnded { _ in
                        guard ownsTimelineScrub else { return }
                        ownsTimelineScrub = false
                        if viewModel.canBeginScrub {
                            viewModel.endScrub()
                        } else {
                            cancelPreview()
                        }
                    }
            )
            .scrubTickFeedback(
                tickTimes: viewModel.chapters.map(\.time),
                scrubTime: scrubDrag != nil ? viewModel.scrubPreviewTime : nil
            )
            .sensoryFeedback(trigger: scrubDrag?.speed) { old, new in
                old != nil && new != nil ? .impact(weight: .light) : nil
            }
            .overlay(alignment: .topLeading) {
                if showsPreview {
                    let previewInset: CGFloat = viewModel.scrubPreviewImage == nil ? 80 : 102
                    // Pin the bubble's bottom above the bar so a speed label
                    // grows it upward instead of over the bar.
                    scrubPreviewBubble
                        .frame(height: Self.scrubBubbleBoxHeight, alignment: .bottom)
                        .position(
                            x: min(
                                max(width * progress, previewInset),
                                max(width - previewInset, previewInset)
                            ),
                            y: -Self.scrubBubbleGap - Self.scrubBubbleBoxHeight / 2
                        )
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            // The custom scrubber is drag-only; expose it to VoiceOver as an
            // adjustable element that seeks through the same skip path.
            .accessibilityElement()
            .accessibilityLabel(Text(.playerProgressPlaybackPosition))
            .accessibilityValue(Text(.playerProgressPositionState(
                PlayerTimeFormatter.formatHMS(displayTime),
                PlayerTimeFormatter.formatHMS(viewModel.duration)
            )))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: viewModel.skipForward()
                case .decrement: viewModel.skipBackward()
                @unknown default: break
                }
            }
        }
        .frame(height: 48)
    }

    /// A drag that ended without `onEnded`, or whose timeline went away.
    private func cancelTimelineDrag() {
        guard ownsTimelineScrub else { return }
        ownsTimelineScrub = false
        if viewModel.isScrubbing { viewModel.cancelScrub() }
    }

    private func cancelPreview() {
        // A skip can have its own pending seek even without a scrub preview.
        guard viewModel.showsScrubPreview else { return }
        viewModel.cancelScrub()
        viewModel.resumeAutoHide()
    }

    private var bufferedFraction: Double? {
        guard viewModel.duration > 0, viewModel.bufferedAheadSeconds > 0 else { return nil }
        return viewModel.bufferedEndFraction
    }

    /// Floating time + chapter readout pinned above the touch point while
    /// scrubbing. Presentation-only: reads the same `scrubPreviewTime` the
    /// seek machinery already maintains.
    private var scrubPreviewBubble: some View {
        VStack(spacing: 6) {
            if let image = viewModel.scrubPreviewImage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 176, height: 99)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            Text(PlayerTimeFormatter.formatHMS(viewModel.scrubPreviewTime))
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.white)
                .monospacedDigit()
            if let chapter = chapterTitle(at: viewModel.scrubPreviewTime) {
                Text(chapter)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            if let speedLabel = scrubDrag?.speed.label {
                Text(speedLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(7)
        .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .fixedSize()
    }

    private func chapterTitle(at time: Double) -> String? {
        guard let chapter = viewModel.chapters.last(where: { $0.time <= time }) else { return nil }
        return chapter.title
            ?? AppLanguage.string(.optionsChapterNumbered(LocaleFormat.integer(chapter.index + 1, locale: locale)), locale: locale)
    }
}

/// The locked player has only one action. A tap anywhere reveals the button,
/// and an explicit second tap unlocks. Keep it available for assistive input.
struct MobilePlayerTouchLock: View {
    let unlock: () -> Void
    @State private var showsUnlock = true
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControl

    var body: some View {
        let visible = showsUnlock || voiceOver || switchControl
        ZStack(alignment: .bottom) {
            Color.clear
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { showsUnlock.toggle() }
                // A touch only reveals the prompt. Voice Control and other
                // assistive actions can unlock even after the prompt fades.
                .accessibilityRepresentation {
                    Button(.playerControlsUnlockTouches, action: unlock)
                        .accessibilityAction(.escape, unlock)
                }
                .accessibilityHidden(visible)

            Button(action: unlock) {
                Label {
                    Text(.playerControlsUnlockTouches)
                } icon: {
                    Image(systemName: "lock.open.fill")
                }
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
            }
            .buttonStyle(MobilePlayerGlassButtonStyle(tint: .black.opacity(0.55), size: 48))
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("player.unlock-touches")
            .accessibilityAction(.escape, unlock)
            .modifier(MobilePlayerChromeVisibility(isVisible: visible))
            .padding(24)
        }
        .task(id: showsUnlock) {
            guard showsUnlock else { return }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            showsUnlock = false
        }
    }
}

/// The player pills' capsule, shared by the intro-skip and buffering-quality
/// pills: a dark scrim with the timer's fill creeping behind the label,
/// brighter while pressed. A button without a timer, such as **Keep quality**,
/// gets the same capsule with no fill.
struct MobilePlayerPillButtonStyle: ButtonStyle {
    let pill: (any PlayerTimedPill)?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: SiloTheme.topBarIconHitSize)
            .background {
                ZStack {
                    Capsule().fill(Color.black.opacity(0.65))
                    if let pill {
                        PlayerPillProgress(
                            pill: pill,
                            color: .white.opacity(configuration.isPressed ? 0.4 : 0.22)
                        )
                    } else if configuration.isPressed {
                        Capsule().fill(Color.white.opacity(0.22))
                    }
                }
                .clipShape(Capsule())
            }
            .overlay {
                Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
            }
            .contentShape(Capsule())
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}

/// Match detail chrome without the extra padding added by native glass
/// button styles. A square label is circular; longer labels form a pill.
/// Chrome uses the 44pt default; the transport cluster passes larger sizes.
struct MobilePlayerGlassButtonStyle: ButtonStyle {
    var tint: Color? = nil
    var size: CGFloat = SiloTheme.topBarIconHitSize

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(minWidth: size)
            .frame(height: size)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
            .siloPlayerGlass(in: Capsule(), tint: tint, interactive: true)
    }
}

/// The standalone close button shown while loading, on Next Up and on
/// errors — when the full controls aren't mounted — follows the same
/// tap/auto-hide state as the controls.
struct MobilePlayerChromeVisibility: ViewModifier {
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            .animation(.easeOut(duration: 0.18), value: isVisible)
    }
}
#endif
