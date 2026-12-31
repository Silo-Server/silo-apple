#if os(tvOS)
import CoreGraphics
import SwiftUI

/// The timeline and buttons stay visible under a menu opened from a button.
struct TVPlayerControls: View {
    fileprivate static let scrubPreviewCardWidth: CGFloat = 340

    let viewModel: PlayerViewModel
    let showsTimelinePreview: Bool
    /// The buffering pill's buttons. The shell draws the pill at the notice
    /// position, outside this overlay, but it follows the intro pill's focus
    /// rules, which live here.
    let bufferingPillFocus: FocusState<TVBufferingQualityPill.Action?>.Binding
    /// The shell's Watch Party sync capsule holds the top-trailing corner,
    /// so the status column starts below it.
    let showsCornerCapsule: Bool
    /// Set while the player shows a TV channel.
    var channelSession: LiveChannelSession? = nil
    var onShowChannels: (LiveTVListOpener) -> Void = { _ in }
    var channelsPresented = false
    /// The button that opened the channel list went down or came up.
    var onChannelsHeld: (Bool) -> Void = { _ in }
    /// Reports the explicit timeline scrub, so the shell can take the
    /// buffering pill out of the focus graph during it as `skipPillLayer`
    /// does for the skip pill.
    let onTimelineScrubbingChange: (Bool) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    /// Flipped on immediately *before* the HUD appears so the scrubber's
    /// focus-lost path treats the resulting blur as a cancel rather than a
    /// commit. Without this, opening the HUD with an in-flight scrub preview
    /// would seek to that preview as a side-effect.
    @State private var cancelPendingScrub: Bool = false
    /// Mirrors the scrubber's explicit timeline-scrub mode (Select on the
    /// puck). Held here so the transport cluster can leave the focus graph
    /// while the scrub is modal.
    @State private var isTimelineScrubbing: Bool = false
    @State private var channelBeforeBrowsing: String?
    /// What had focus when Up or Down went down, before tvOS moved it.
    private enum PressOrigin {
        case timeline, button(TVPlayerTransportCluster.FocusTarget), shelf(TVPlayerShelfPlace), corner
    }
    @State private var pressOrigin: PressOrigin?
    /// Where Back from the channel list returns.
    @State private var browsingOrigin = PressOrigin.button(.channels)
    /// Bumped each time the controls hide, which replaces the skip pill's
    /// view (see `skipPillLayer`).
    @State private var skipPillGeneration = 0
    @State private var isBehindLive = false
    @State private var currentChapter: Int?
    /// When the film ends, to the minute.
    @State private var end: Date?

    @FocusState private var isScrubberFocused: Bool
    @FocusState private var focusedTransportButton: TVPlayerTransportCluster.FocusTarget?
    @FocusState private var isSkipPillFocused: Bool
    @FocusState private var shelfFocus: TVPlayerShelfRow?
    @State private var shelfPlaces = TVPlayerShelfPlaces()
    /// Go to Live or Return to, in the corner the skip pill takes first.
    private enum Corner: Hashable { case goLive, returnTo(Double) }
    @FocusState private var cornerFocus: Corner?

    private var isHUDPresented: Bool { viewModel.isHUDPresented }

    /// The skip pill on screen: Skip Intro, or Skip Recap or Skip Credits,
    /// which waits behind it (see `PlayerViewModel.skipPill`).
    private var skipPill: IntroSkipPrompt.Pill? { viewModel.skipPill }

    /// Which timed pill is up. Only a timed pill takes focus as it appears;
    /// the untimed one that returns with the controls never does.
    private var timedSkipPill: IntroSkipPrompt.Segment? {
        skipPill.flatMap { $0.isTimed ? $0.segment : nil }
    }

    private var hidesSkipPillForScrub: Bool {
        viewModel.showControls && isTimelineScrubbing
    }

    private var isShelfOpen: Bool { hasShelfFocus || hasPanel || (isHUDPresented && viewModel.tvMenu == .info) }
    /// A channel card's panel has focus.
    @State private var hasPanel = false
    @State private var hasShelfFocus = false
    /// The controls just opened, and focus is on its way to Pause.
    @State private var awaitsLanding = false

    var body: some View {
        // In two parts, or the compiler gives up on the chain.
        layers
        .onChange(of: viewModel.showControls) { _, shown in
            guard !shown else { return }
            skipPillGeneration += 1
            // The rows open at what plays the next time, not where they were left.
            shelfPlaces = TVPlayerShelfPlaces()
        }
        .onChange(of: isTimelineScrubbing) { _, scrubbing in
            onTimelineScrubbingChange(scrubbing)
        }
        // The scrub state goes with this overlay; don't leave the shell's copy
        // holding the pill out of the focus graph after an unmount mid-scrub.
        .onDisappear {
            if isTimelineScrubbing { onTimelineScrubbingChange(false) }
        }
        // A timeline scrub opens on a paused player. When playback resumes
        // from outside the scrubber (Play/Pause, Now Playing, a remote, the
        // room, or the AI subtitles job), drop the preview without seeking.
        // Left up, the bar would show the paused position over moving video,
        // and the auto-hide removes the scrubber before its blur can end it.
        // The scrub pinned the controls, and a room or remote play does not
        // re-arm their auto-hide, so re-arm it here.
        .onChange(of: viewModel.isPlaying) { _, playing in
            guard playing, isTimelineScrubbing else { return }
            viewModel.cancelScrub()
            isTimelineScrubbing = false
            viewModel.resumeAutoHide()
        }
        // Re-arm the auto-hide whenever focus moves between transport controls,
        // so navigating the overlay doesn't let the fixed 5s timer hide it (and
        // the user's focus) out from under them mid-interaction.
        .onChange(of: isScrubberFocused) { _, focused in
            guard focused else { return }
            // The first time they open, tvOS enters the controls at the timeline,
            // whatever was asked for. Select there would start a jump.
            if awaitsLanding {
                awaitsLanding = false
                focusedTransportButton = .playPause
            }
            rearmAutoHideOnFocusMove()
        }
        .background {
            TVFocusReader(focus: $focusedTransportButton) { _, target in
                if target != nil {
                    awaitsLanding = false
                    rearmAutoHideOnFocusMove()
                }
            }
            TVFocusReader(focus: $shelfFocus) { _, target in
                if hasShelfFocus != (target != nil) { hasShelfFocus = target != nil }
                if target != nil { rearmAutoHideOnFocusMove() }
            }
        }
        // The buffering pill's buttons too: controls that hid with focus on
        // Keep quality would let the next Select send Lower quality.
        .onChange(of: bufferingPillFocus.wrappedValue) { _, target in
            if target != nil { rearmAutoHideOnFocusMove() }
        }
        .onChange(of: cornerFocus) { _, target in
            if target != nil { rearmAutoHideOnFocusMove() }
        }
        .onChange(of: corner) { old, new in
            // The button left with what it offered.
            if old != nil, new != old, viewModel.showControls, hasNoFocus { focusTransport() }
        }
        // From the start: controls that went away with a row open left it set.
        .onChange(of: isShelfOpen && viewModel.showControls, initial: true) { _, open in
            if viewModel.isTVShelfOpen != open { viewModel.isTVShelfOpen = open }
        }
        .onChange(of: channelSession?.channelId) { _, _ in if viewModel.showControls { refreshChannelRows() } }
        .onChange(of: viewModel.showControls, initial: true) { _, shown in
            if shown, channelSession != nil { refreshChannelRows() }
        }
        // And the skip pill: a viewer who moves Up onto the untimed pill must
        // not have the controls, and the pill with them, hide under them.
        .onChange(of: isSkipPillFocused) { _, focused in
            if focused { rearmAutoHideOnFocusMove() }
        }
        // TV sleep discards the app's focus state, and a Watch Party player
        // stays open through it (others close when the app leaves the
        // foreground) with `showControls` true — so on wake the idle overlay is
        // already mounted, its `onAppear` seed never re-fires, and nothing is
        // focused. With no focused descendant, Menu presses never reach the
        // shell-level `onExitCommand` in PlayerView, stranding the user until
        // they d-pad onto the transport row. Re-seed a deterministic focus
        // target when the scene becomes active again.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // Defer one turn so the write lands after the focus engine has
            // reattached to the foregrounded scene; a same-transaction claim
            // can get dropped.
            DispatchQueue.main.async {
                reseedFocusAfterWake()
            }
        }
    }

    private var layers: some View {
        ZStack {
            if showsTimelinePreview && !viewModel.showControls && !isHUDPresented {
                timelinePreviewOverlay
                    .transition(.opacity)
            }
            if !viewModel.showControls, !viewModel.offersPause, !viewModel.isLoading, !viewModel.isScrubbing,
               !viewModel.isBuffering, !channelsPresented, !showsCornerCapsule {
                TVPlayerPausedCapsule()
            }
            if viewModel.showControls {
                idleOverlay
                    .disabled(isHUDPresented || channelsPresented)
                    .accessibilityHidden(isHUDPresented || channelsPresented)
                    .transition(.opacity)
            }
            if isHUDPresented {
                TVPlayerInfoHUD(viewModel: viewModel)
                    .environment(\.isTVChannelMenu, channelSession != nil)
                    .transition(.opacity)
            } else {
                skipPillLayer
                    .transition(.opacity)
                cornerButton.disabled(hasPanel)
                skipPillSeekPresses
                channelPresses
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isHUDPresented)
        .animation(.easeOut(duration: 0.2), value: skipPill?.segment)
        .task(id: channelsPresented) {
            guard !channelsPresented, let previous = channelBeforeBrowsing else { return }
            channelBeforeBrowsing = nil
            // Dismissing the station list restores the button that opened it.
            // A new station has its own loading and focus sequence.
            await Task.yield()
            guard !Task.isCancelled, previous == channelSession?.channelId,
                  viewModel.showControls, !isHUDPresented else { return }
            switch browsingOrigin {
            case .timeline: isScrubberFocused = true
            case .button(let button): focusedTransportButton = button.isAvailable(in: viewModel) ? button : .playPause
            case .shelf(let place): shelfFocus = place.row
            case .corner: focusedTransportButton = .playPause
            }
            viewModel.resumeAutoHide()
        }
        .onChange(of: isHUDPresented) { _, presented in
            guard !presented else { return }
            cancelPendingScrub = false
            guard viewModel.showControls else { return }
            let menu = viewModel.tvMenu
            if menu == .info {
                shelfFocus = .info
            } else if TVPlayerMenu.controls(for: viewModel).contains(menu) {
                focusedTransportButton = .menu(menu)
            } else {
                focusTransport()
            }
        }
        .onChange(of: timedSkipPill) { _, segment in
            if segment != nil {
                // The pill takes focus as it appears, except from a viewer who
                // is mid-interaction: the HUD's focus graph, or a timeline
                // scrub, which commits its seek when it loses focus. The pill
                // still shows and its timer still runs; it stays reachable by
                // direction.
                // With the controls hidden the press capture owns focus and
                // already routes Select to the pill.
                if viewModel.showControls && !isHUDPresented &&
                    !isTimelineScrubbing && !viewModel.isScrubbing {
                    // A turn later: the skip that brought the pill can bring
                    // the controls up too, and they seed the timeline first.
                    DispatchQueue.main.async { isSkipPillFocused = true }
                }
            } else {
                // The timed pill went, or lost its timer with the controls up.
                // The untimed pill does not keep the focus the timed one had.
                isSkipPillFocused = false
                // Hand focus back to the transport while the controls are
                // still up, instead of leaving nothing focused. A viewer who
                // already moved onto the transport keeps their place. A
                // buffering pill that was waiting on this one shows in the
                // same update and takes the hand-off itself.
                if viewModel.showControls && !isHUDPresented &&
                    hasNoFocus && !viewModel.showBufferingPill {
                    focusTransport()
                }
            }
        }
        // The slow connection prompt never takes focus by itself. It hands it
        // back when it goes.
        .onChange(of: viewModel.bufferingPill?.kind) { _, kind in
            if kind == nil {
                bufferingPillFocus.wrappedValue = nil
                // The controller holds a buffering pill back while a skip pill
                // shows, so a skip pill appearing in the same update takes the
                // hand-off instead.
                if viewModel.showControls && !isHUDPresented &&
                    hasNoFocus && timedSkipPill == nil {
                    focusTransport()
                }
            }
        }
    }

    private func reseedFocusAfterWake() {
        if viewModel.showControls && !isHUDPresented && !channelsPresented {
            // The skip pills are disabled during a timeline scrub, so a claim
            // on them would land nowhere; the scrubber owns focus then.
            if timedSkipPill != nil && !isTimelineScrubbing && !isSkipPillFocused {
                isSkipPillFocused = true
            } else if hasNoFocus {
                focusTransport()
            }
        }
    }

    private var hasNoFocus: Bool {
        focusedTransportButton == nil && !isScrubberFocused && shelfFocus == nil && cornerFocus == nil
            && !isSkipPillFocused && bufferingPillFocus.wrappedValue == nil
    }

    /// Where focus goes when nothing more pressing holds it: Play/Pause, whose
    /// filled disc is easy to see and whose Select is safe to guess. A viewer
    /// who is skipping or scrubbing gets the timeline instead, so the next
    /// Left or Right carries on.
    private func focusTransport() {
        if isTimelineScrubbing || viewModel.isWorkingTimeline {
            isScrubberFocused = true
        } else {
            focusedTransportButton = .playPause
        }
    }

    private func rearmAutoHideOnFocusMove() {
        guard viewModel.showControls, !isHUDPresented, !channelsPresented else { return }
        viewModel.revealControls()
    }

    // MARK: - Idle overlay

    private var timelinePreviewOverlay: some View {
        TVPlayerChrome(isTimelineOnly: true) {} corner: {} timeline: {
            VStack(spacing: 8) {
                TVPassiveTimelineBar(viewModel: viewModel)
                timeRow
            }
            .mediaLayoutDirection()
        } buttons: {} shelf: {}
        .allowsHitTesting(false)
    }

    private var idleOverlay: some View {
        ZStack {
            TVPlayerChrome(isShelfOpen: isShelfOpen, isMenuOpen: isHUDPresented, isCovered: viewModel.showsTVInfo) {
                titleHeader
            } corner: {
                clock
            } timeline: {
                // tvOS would come back from a panel to the first of these.
                timeline.disabled(hasPanel)
            } buttons: {
                buttons.disabled(hasPanel)
            } shelf: {
                shelf
            }
            TVScrubPreviewLayer(viewModel: viewModel).ignoresSafeArea()
        }
        .onAppear {
            TVControlsTiming.shared.appeared()
            guard !isHUDPresented, !channelsPresented, channelBeforeBrowsing == nil else { return }
            focusedTransportButton = nil
            // The controls always open on Play/Pause. A pill that is up never
            // takes this focus; Select over the picture answers it.
            if isTimelineScrubbing {
                focusTransport()
            } else {
                isScrubberFocused = false
                awaitsLanding = true
                focusedTransportButton = .playPause
            }
        }
    }

    private var clock: some View {
        TVPlayerClock(timeZone: playerClockZone(viewModel), ends: { _ in
            if let program = viewModel.liveChannelPlay?.program { return program.endAt }
            return end
        }) {
            TVPlayerSleepCapsule(timer: viewModel.sleepTimer)
        }
        .background { if channelSession == nil { EndTimeReader(viewModel: viewModel, end: $end) } }
        // The Watch Party capsule holds the corner itself.
        .padding(.top, showsCornerCapsule ? 56 : 0)
    }

    /// Lower right, above the transport while the controls are up and closer
    /// to the corner when they hide. One pill at a time: Skip Intro, or Skip
    /// Recap or Skip Credits behind it. Fades in, and fades out when its timer
    /// runs out; Select and Menu take it down instantly (see
    /// `PlayerViewModel.selectIntroSkipPrompt` and `skipCurrentSegment`).
    ///
    /// One focus owner at a time (docs/tvos-focus.md). With the controls
    /// hidden, the shell's press capture owns the remote and routes Select to
    /// the pill, so the pill is not focusable and is drawn lit as the Select
    /// target. With the controls up it is an ordinary button in the native
    /// focus graph, and Down moves on to the transport while its timer runs;
    /// Left and Right seek (see `skipPillSeekPresses`). The untimed pill that
    /// returns with the controls draws no fill and is reached by Up from the
    /// scrubber.
    @ViewBuilder
    private var skipPillLayer: some View {
        if let pill = skipPill {
            TVIntroSkipPill(
                pill: pill,
                isSelectTarget: !viewModel.showControls && !isHUDPresented
            ) {
                if pill.segment == .intro {
                    viewModel.activateIntroSkipPrompt()
                } else {
                    viewModel.skipCurrentSegment()
                }
            }
            // Out of the focus graph during a timeline scrub, like the
            // transport row: a drag that drifts upward would otherwise land
            // here and cancel the scrub.
            .disabled(!viewModel.showControls || isTimelineScrubbing)
            .focused($isSkipPillFocused)
            // Its own focus region, sized to the pill: a section spanning the
            // screen would hold Down inside it instead of handing focus to the
            // transport below.
            .focusSection()
            // Gone for a timeline scrub, where it is disabled anyway: at this
            // height it would cover the scrub preview card. Only while the
            // controls show, so the press capture's Select target is never
            // invisible.
            .opacity(hidesSkipPillForScrub ? 0 : 1)
            .accessibilityHidden(hidesSkipPillForScrub)
            // A new view each time the controls hide. A timed pill outlives
            // the controls, and hiding them disables it where it stands: a
            // disabled view keeps focus and swallows presses until the next
            // move. Replacing it drops focus at once, so focus falls to the
            // shell's press capture as it does when the transport leaves, and
            // the pill is drawn lit as the Select target.
            .id(skipPillGeneration)
            .modifier(TVPlayerCornerPlace(isShelfOpen: isShelfOpen))
        }
    }

    /// What the corner offers once no skip pill needs it.
    private var corner: Corner? {
        guard skipPill == nil else { return nil }
        if let returnPoint = viewModel.returnPoint { return .returnTo(returnPoint) }
        // The position moves with the clock, so read the lag from a tick.
        return viewModel.showControls && isBehindLive ? .goLive : nil
    }

    @ViewBuilder private var cornerButton: some View {
        if let corner, !isTimelineScrubbing {
            TVPlayerButton(
                title: corner == .goLive ? .tvPlayerGoLive : .playerReturnTo(returnTime),
                systemImage: corner == .goLive ? "dot.radiowaves.left.and.right" : "arrow.uturn.backward",
                focus: $cornerFocus, target: corner,
                identifier: corner == .goLive ? "player.go-live" : "player.return",
                // Over the picture, Select answers it.
                isLit: !viewModel.showControls, isProminent: true, allowsFocus: viewModel.showControls,
                countdown: corner == .goLive ? nil : viewModel.returnOffer
            ) {
                focusedTransportButton = .playPause
                if corner == .goLive { viewModel.goToLiveChannelPoint() } else { viewModel.goToReturnPoint() }
            }
            .focusSection()
            .modifier(TVPlayerCornerPlace(isShelfOpen: isShelfOpen))
            .transition(.opacity)
        }
        if channelSession != nil, viewModel.showControls {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let behind = liveChannelIsBehind(viewModel, at: context.date)
                Color.clear.onChange(of: behind, initial: true) { _, behind in isBehindLive = behind }
            }
            .frame(width: 1, height: 1)
            .accessibilityHidden(true)
        }
    }

    private var returnTime: String { PlayerTimeFormatter.formatHMS(viewModel.returnPoint ?? 0) }

    /// Left and Right while a skip pill holds focus: a tap skips and a hold
    /// starts a hold seek, as with the controls hidden. A pill is its own focus
    /// section with nothing beside it, so these presses have no native target
    /// and would otherwise do nothing until the pill goes. Physical presses
    /// only, like the scrubber's: a swipe's stray move command must not seek.
    /// Up and Down keep their native moves. Not while the HUD is up, which
    /// owns the remote.
    private var skipPillSeekPresses: some View {
        TVDirectionalPressGestureView(
            isActive: isSkipPillFocused && !channelsPresented &&
                viewModel.showControls && !isHUDPresented,
            onArrowTap: { direction in
                switch direction {
                case .left: viewModel.skipBackward()
                case .right: viewModel.skipForward()
                case .up, .down: break
                }
            },
            onArrowHoldBegin: { direction in
                switch direction {
                case .left: viewModel.beginHoldSeek(forward: false)
                case .right: viewModel.beginHoldSeek(forward: true)
                case .up, .down: break
                }
            }
        )
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Up and Down inside a channel's controls: a tap keeps its native move,
    /// a hold opens the channel list and takes that move back on return.
    @ViewBuilder
    private var channelPresses: some View {
        if channelSession != nil {
            TVVerticalPressObserver(
                // Over the bare picture too, where a tap is the shell's.
                isActive: !isHUDPresented && !channelsPresented && !isTimelineScrubbing && !hasPanel,
                onBegan: {
                    pressOrigin = isScrubberFocused ? .timeline
                        : shelfFocus.map { .shelf(shelfPlaces[$0]) } ?? focusedTransportButton.map { .button($0) } ?? .corner
                },
                onHold: { _ in
                    onChannelsHeld(true)
                    guard viewModel.showControls else { return onShowChannels(.hold) }
                    showChannels(from: pressOrigin ?? .button(.playPause), opener: .hold)
                },
                onRelease: { onChannelsHeld(false) }
            )
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func showChannels(from origin: PressOrigin, opener: LiveTVListOpener = .other) {
        browsingOrigin = origin
        channelBeforeBrowsing = channelSession?.channelId
        viewModel.pinControlsVisible()
        onShowChannels(opener)
    }

    // MARK: - The parts of the controls

    private var timeRow: some View { TVPlayerTimeRow(viewModel: viewModel) }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVPlayerScrubber(
                viewModel: viewModel,
                isFocused: $isScrubberFocused,
                onExitWhenIdle: {
                    // The pills are the most transient things on screen, so
                    // Menu takes one down first and the press ends there.
                    if viewModel.dismissBufferingPill() { return }
                    if viewModel.dismissIntroSkipPrompt() { return }
                    if viewModel.dismissSegmentSkipPrompt() { return }
                    viewModel.dismissControls()
                },
                isTimelineScrubbing: $isTimelineScrubbing,
                cancelOnBlur: cancelPendingScrub
            )
            timeRow
        }
        .mediaLayoutDirection()
    }

    private var buttons: some View {
        TVPlayerTransportCluster(
            viewModel: viewModel,
            onOpenHUD: openHUD,
            allowsFocus: !isHUDPresented && !channelsPresented && !isTimelineScrubbing
                && !(isScrubberFocused && viewModel.isScrubbing),
            channelSession: channelSession,
            onShowChannels: { showChannels(from: .button(.channels), opener: .button) },
            focusedButton: $focusedTransportButton
        )
        .mediaLayoutDirection()
        .opacity(isTimelineScrubbing ? 0 : 1)
        .overlay(alignment: .leading) {
            if isTimelineScrubbing {
                Text(.playerScrubberHint).font(.system(size: 25, weight: .semibold)).foregroundStyle(.white)
            }
        }
    }

    // MARK: Rows

    private var shelfRows: [TVPlayerShelfRow] {
        if channelSession != nil {
            let rows = LiveTVStore.shared.stream.rows
            return (rows.recent.isEmpty ? [] : [.recentChannels]) + (rows.neighbours == nil ? [] : [.neighbours]) + [.info]
        }
        return (viewModel.chapters.isEmpty || !viewModel.canRequestSeek ? [] : [.chapters])
            + (viewModel.isWatchPartyPlayback || upNext.isEmpty && viewModel.nextUpCarouselItems.isEmpty ? [] : [.upNext])
            + [.info]
    }

    /// A shuffle has one pick; a series goes on in its own order.
    private var upNext: [PlayerNextUpEpisode] {
        if viewModel.shuffleState == nil, !viewModel.upcomingEpisodes.isEmpty { return viewModel.upcomingEpisodes }
        return viewModel.nextUpEpisode.map { [$0] } ?? []
    }

    private var shelf: some View {
        TVPlayerShelf(rows: shelfRows, focus: $shelfFocus, title: title, isHeld: hasPanel, onBack: leaveShelf) { row in
            switch row {
            case .chapters:
                TVPlayerChapterRow(viewModel: viewModel, current: currentChapter, focus: $shelfFocus, place: shelfPlaces.place(in: row), onMove: rearmAutoHideOnFocusMove)
                    .equatable()
            case .upNext:
                TVPlayerUpNextRow(viewModel: viewModel, episodes: upNext, focus: $shelfFocus, place: shelfPlaces.place(in: row), onMove: rearmAutoHideOnFocusMove)
                    .equatable()
            case .recentChannels, .neighbours:
                TVPlayerChannelRow(
                    row: row, store: .shared, focus: $shelfFocus, place: shelfPlaces.place(in: row),
                    select: { channelSession?.select($0) },
                    showList: { scope, channelID in
                        LiveTVStore.shared.show(scope)
                        LiveTVStore.shared.playerListEntry = channelID
                        // The list leads back to the picture, not to the rows.
                        viewModel.dismissControls()
                        onShowChannels(.other)
                    },
                    close: viewModel.dismissControls,
                    onPanel: {
                        hasPanel = $0
                        if $0 { viewModel.pinControlsVisible() } else { viewModel.resumeAutoHide() }
                    },
                    onMove: rearmAutoHideOnFocusMove
                )
                .equatable()
            case .info:
                TVPlayerInfoRow(
                    version: locale.identifier, overview: viewModel.metadata.overview, time: programTime, facts: { facts },
                    focus: $shelfFocus
                ) { openHUD(.info) }
                .equatable()
            }
        }
        .disabled(isTimelineScrubbing)
        .opacity(isTimelineScrubbing ? 0 : 1)
        // Keeps the playback clock out of the rows.
        .background { CurrentChapterReader(viewModel: viewModel, index: $currentChapter) }
    }

    private func title(_ row: TVPlayerShelfRow) -> Text {
        switch row {
        case .chapters: Text(.optionsTabChapters)
        case .upNext:
            // A shuffle can go on with a film.
            Text(upNext.first.map { $0.isEpisode ? .tvPlayerNextEpisodes : .upNextHeading } ?? .upNextOnDeck)
        case .recentChannels: Text(.tvPlayerRecentChannels)
        case .neighbours: Text(.tvPlayerMoreIn(AppLanguage.isolated(LiveTVStore.shared.stream.rows.neighbours?.scope.name ?? "")))
        case .info: Text(.optionsTabInfo)
        }
    }

    private func leaveShelf() {
        focusedTransportButton = .playPause
    }

    private func refreshChannelRows() {
        let store = LiveTVStore.shared
        store.stream.rows.refresh(for: store.stream.channel, store: store)
    }

    private var programTime: String? {
        guard let program = viewModel.liveChannelPlay?.program else { return nil }
        return LiveTVStore.shared.format(locale: locale).zonedTimeRange(program.startAt, program.endAt)
    }

    private var facts: [TVPlayerFact] {
        var facts = viewModel.playingFacts(locale: locale)
        if let channelSession {
            let store = LiveTVStore.shared
            if let next = store.nowAndNext(for: channelSession.channelId).next, let title = next.gridTitle(locale: locale) {
                let time = store.format(locale: locale).time(next.shownStart)
                facts.append(TVPlayerFact(label: .tvPlayerNextLabel, value: "\(title), \(time)"))
            }
        }
        return facts
    }

    // MARK: Title

    @ViewBuilder private var titleHeader: some View {
        if let channelSession {
            let program = viewModel.liveChannelPlay?.program
            TVPlayerChannelHeader(
                channel: channelSession.channel,
                title: heroTitleText.isEmpty ? channelSession.channel?.name ?? "" : heroTitleText,
                mark: program?.playerMark(at: .now),
                line: [program.flatMap { LiveTVStore.shared.format(locale: locale).episodeLine($0) }, program?.rating]
                    .compactMap { $0 }.joined(separator: " · "), // i18n-ignore: punctuation between an episode and its rating
                kind: program?.programKind
            ) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    TVPlayerLiveBadge(behind: liveChannelIsBehind(viewModel, at: context.date)
                        ? viewModel.liveChannelPlay.map { $0.tune.livePosition(at: context.date) - viewModel.currentTime } : nil)
                }
            }
        } else if !heroTitleText.isEmpty {
            let series = viewModel.metadata.seriesTitle.flatMap { $0.isEmpty ? nil : $0 }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: series ?? heroTitleText).font(.system(size: 44, weight: .bold)).lineLimit(2)
                let line = [
                    viewModel.metadata.episodeTag, series == nil ? nil : heroTitleText,
                    series == nil ? viewModel.metadata.year.map { LocaleFormat.integer($0, locale: locale) } : nil,
                    viewModel.duration > 0 ? PlayerTimeFormatter.formatRuntime(viewModel.duration) : nil
                ].compactMap { $0 }
                Text(verbatim: line.joined(separator: " · ")) // i18n-ignore: punctuation between facts
                    .font(.system(size: 27, weight: .medium)).foregroundStyle(.white.opacity(0.82)).lineLimit(1)
            }
            .foregroundStyle(.white)
            .accessibilityElement(children: .combine)
        }
    }

    private var heroTitleText: String {
        viewModel.metadata.primaryTitle.isEmpty
            ? viewModel.title
            : viewModel.metadata.primaryTitle
    }

    // MARK: - HUD open/close

    private func openHUD(_ menu: TVPlayerMenu) {
        cancelPendingScrub = true
        focusedTransportButton = nil
        viewModel.openHUD(menu)
    }
}

/// The corner button stands at the end of the button row, and goes up with it.
struct TVPlayerCornerPlace: ViewModifier {
    let isShelfOpen: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, TVPlayerMetrics.margin)
            .padding(.bottom, TVPlayerMetrics.buttonsBottom + 2
                + (isShelfOpen ? TVPlayerMetrics.shelfOpen - TVPlayerMetrics.shelfPeek : 0))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .ignoresSafeArea()
            .animation(.easeOut(duration: 0.24), value: isShelfOpen)
    }
}

/// A channel over its program, at the top of the picture.
struct TVPlayerChannelHeader<Badge: View>: View {
    let channel: LiveTVChannel?
    let title: String
    var mark: LiveTVMark?
    var line = ""
    var kind: LiveTVProgramKind?
    @ViewBuilder let badge: Badge

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                if let channel {
                    LiveTVChannelTile(channel: channel, size: 52)
                    if let number = channel.number, !number.isEmpty { Text(verbatim: number).fontWeight(.bold).monospacedDigit() }
                    Text(verbatim: channel.name)
                }
                badge
            }
            .font(.system(size: 27, weight: .medium))
            .padding(.bottom, 6)
            Text(verbatim: title).font(.system(size: 44, weight: .bold)).marked(mark, orElse: .shortensTitle)
            if !line.isEmpty || kind != nil {
                HStack(spacing: 18) {
                    if !line.isEmpty { Text(verbatim: line) }
                    if let kind { LiveTVKindLabel(kind: kind).layoutPriority(1) }
                }
                .font(.system(size: 27, weight: .medium)).foregroundStyle(.white.opacity(0.82))
            }
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

/// Live in red, or how far the viewer is behind.
struct TVPlayerLiveBadge: View {
    /// Seconds behind live; nil at live.
    let behind: Double?

    var body: some View {
        HStack(spacing: 9) {
            if let behind {
                Text(.tvLiveAtPosition(PlayerTimeFormatter.formatHMS(behind)))
            } else {
                Circle().fill(.white).frame(width: 10, height: 10)
                Text(.tvPlayerLive)
            }
        }
        .font(.system(size: 22, weight: .bold)).monospacedDigit()
        .padding(.horizontal, 16).padding(.vertical, 5)
        .background(behind == nil ? Color(red: 0.77, green: 0.09, blue: 0.11) : Color(white: 0.29).opacity(0.92), in: Capsule())
    }
}

extension PlayerViewModel {
    /// Aether measures from the bottom of the picture, including the safe area
    /// outside the controls. Leave room for the preview's image and time as well.
    func tvSubtitleClearance(showsTimelinePreview: Bool = false) -> CGFloat {
        guard !isStartingPlayback, !isHoldSeeking, !showsTVInfo else { return 0 }
        guard showControls || channelControlsFade != nil else {
            return showsTimelinePreview ? TVPlayerMetrics.peekHeight : 0
        }
        if isTVShelfOpen { return TVPlayerMetrics.openDockHeight }
        if isHUDPresented && tvPlaybackDetail == .chapters { return 580 }
        return isScrubbing && scrubPreviewImage != nil ? TVPlayerMetrics.dockHeight + 260 : TVPlayerMetrics.dockHeight
    }

    /// What reaches the screen, in a row each. The exact figures are in Stats.
    func playingFacts(locale: Locale) -> [TVPlayerFact] {
        let stats = playbackStats
        var facts: [TVPlayerFact] = []
        if let video = stats.video.summary { facts.append(.init(label: .playerHudVideo, value: video)) }
        let track = audioTracks.first { $0.trackId == selectedAudioId } ?? (audioTracks.count == 1 ? audioTracks.first : nil)
        if let track {
            let format = [TrackLabels.audioCodec(track.codec), track.channelCountLabel].compactMap { $0 }.joined(separator: " ")
            facts.append(.init(
                label: .playerHudAudio, value: format.isEmpty ? track.primaryLabel : "\(track.primaryLabel) · \(format)"
            ))
        }
        facts.append(.init(
            label: .playerHudSubtitles,
            value: subtitleTracks.first { $0.trackId == selectedSubtitleId }?.singleLineLabel
                ?? AppLanguage.string(.playerTracksSubtitlesOff, locale: locale)
        ))
        if let method = stats.playMethod { facts.append(.init(label: .playerHudPlayback, value: method)) }
        return facts
    }
}

private extension PlayerViewModel {
    /// The scrub preview while scrubbing, otherwise the playhead.
    var timelineDisplayTime: Double {
        isScrubbing ? scrubPreviewTime : currentTime
    }

    var timelineProgressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(timelineDisplayTime / duration, 0), 1)
    }
}

/// Keeps the playback clock out of the clock in the corner, which only changes
/// with the minute.
private struct EndTimeReader: View {
    let viewModel: PlayerViewModel
    @Binding var end: Date?

    var body: some View {
        // In a pause it moves on with the time of day.
        TimelineView(.everyMinute) { _ in
            let end = minute(at: Date())
            Color.clear.onChange(of: end, initial: true) { _, now in self.end = now }
        }
        .accessibilityHidden(true)
    }

    private func minute(at now: Date) -> Date? {
        guard viewModel.duration > 0, let end = PlayerEndTime.date(
            now: now, remaining: viewModel.duration - viewModel.timelineDisplayTime, speed: viewModel.nominalPlaybackSpeed
        ) else { return nil }
        return Date(timeIntervalSinceReferenceDate: (end.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60)
    }
}

/// Under the timeline: where the viewer is and what is left. A channel says
/// when its program started instead. It reads the playback clock, so clock
/// ticks re-render this view rather than the whole overlay.
private struct TVPlayerTimeRow: View {
    let viewModel: PlayerViewModel
    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            // The time left of a program runs on while the picture stands.
            if program != nil { TimelineView(.periodic(from: .now, by: 1)) { _ in row } } else { row }
        }
        .font(.system(size: 27, weight: .semibold))
        .foregroundStyle(.white)
        .monospacedDigit()
        .lineLimit(1)
    }

    private var row: some View {
        HStack(spacing: 22) {
            Text(verbatim: leading)
            if let note = viewModel.timelineNote {
                Text(note).fontWeight(.semibold)
            } else if let chapter {
                Text(verbatim: chapter).fontWeight(.medium).foregroundStyle(.white.opacity(0.76))
            }
            Spacer(minLength: 0)
            Text(verbatim: trailing)
        }
    }

    private var program: LiveTVProgram? { viewModel.liveChannelPlay?.program }

    private var leading: String {
        // While a place is picked, a channel says which moment it is as well.
        if let program {
            let store = LiveTVStore.shared
            var moment = program.startAt
            if viewModel.isScrubbing, let live = viewModel.liveChannelPosition {
                moment = store.serverNow.addingTimeInterval(viewModel.timelineDisplayTime - live)
            }
            return store.format(locale: locale).time(moment)
        }
        return PlayerTimeFormatter.formatHMS(viewModel.timelineDisplayTime)
    }

    private var trailing: String {
        if let program {
            let format = LiveTVStore.shared.format(locale: locale)
            let left = liveTVMinutesLeft(until: program.endAt, at: LiveTVStore.shared.serverNow)
            return AppLanguage.string(.tvProgressTimeLeft(format.duration(minutes: left)), locale: locale)
        }
        guard viewModel.duration > 0 else { return "" }
        return "−\(PlayerTimeFormatter.formatHMS(max(0, viewModel.duration - viewModel.timelineDisplayTime)))"
    }

    private var chapter: String? {
        guard let current = viewModel.chapters.last(where: { $0.time <= viewModel.timelineDisplayTime }) else { return nil }
        return current.title ?? AppLanguage.string(
            .optionsChapterNumbered(LocaleFormat.integer(current.index + 1, locale: locale)), locale: locale
        )
    }
}

/// Non-interactive progress bar shown while the controls are hidden.
private struct TVPassiveTimelineBar: View {
    let viewModel: PlayerViewModel

    var body: some View {
        GeometryReader { geo in
            TVPlayerTimelineTrack(
                viewModel: viewModel, progress: viewModel.timelineProgressFraction, width: geo.size.width,
                height: 7, trackOpacity: 0.24
            )
            .overlay(alignment: .leading) {
                Circle().fill(.white).frame(width: TVPlayerMetrics.restingPuck, height: TVPlayerMetrics.restingPuck)
                    .offset(x: geo.size.width * viewModel.timelineProgressFraction - TVPlayerMetrics.restingPuck / 2)
            }
            .frame(height: 26, alignment: .center)
        }
        .frame(height: 26)
    }
}

/// Still preview card that follows the scrubber puck while scrubbing.
private struct TVScrubPreviewLayer: View {
    private typealias Layout = TVPlayerControls

    let viewModel: PlayerViewModel

    var body: some View {
        if viewModel.isScrubbing, let image = viewModel.scrubPreviewImage {
            GeometryReader { proxy in
                scrubPreviewCard(image)
                    .frame(width: Layout.scrubPreviewCardWidth)
                    .padding(.leading, scrubPreviewLeadingInset(in: proxy.size.width))
                    .padding(.bottom, TVPlayerMetrics.dockHeight + 16)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: .infinity,
                        alignment: .bottomLeading
                    )
            }
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func scrubPreviewCard(_ image: CGImage) -> some View {
        VStack(spacing: 8) {
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 320, height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(PlayerTimeFormatter.formatHMS(viewModel.scrubPreviewTime))
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .monospacedDigit()
        }
        .padding(10)
        .siloPlayerGlass(
            in: RoundedRectangle(cornerRadius: 20, style: .continuous),
            tint: Color.black.opacity(0.28)
        )
        .shadow(color: .black.opacity(0.5), radius: 18, y: 7)
    }

    /// Aligns the preview with the scrubber puck while keeping the complete
    /// card inside the same horizontal bounds as the transport timeline.
    private func scrubPreviewLeadingInset(in containerWidth: CGFloat) -> CGFloat {
        let trackWidth = max(containerWidth - (TVPlayerMetrics.margin * 2), 0)
        let playheadCenter = TVPlayerMetrics.margin
            + (trackWidth * CGFloat(viewModel.timelineProgressFraction))
        let minimumLeading = TVPlayerMetrics.margin
        let maximumLeading = containerWidth
            - TVPlayerMetrics.margin
            - Layout.scrubPreviewCardWidth
        return min(
            max(playheadCenter - (Layout.scrubPreviewCardWidth / 2), minimumLeading),
            maximumLeading
        )
    }
}
#endif
