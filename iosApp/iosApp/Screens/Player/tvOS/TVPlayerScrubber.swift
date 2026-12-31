#if os(tvOS)
import SwiftUI

/// The channel advances independently of the viewer, including while paused.
struct TVChannelTimeline {
    let position: Double

    @MainActor
    init?(_ player: PlayerViewModel, at now: Date) {
        guard player.isLiveChannelPlayback else { return nil }
        position = player.liveChannelPlay?.tune.livePosition(at: now) ?? 0
    }

    func fraction(of duration: Double) -> Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    func hasAired(_ seconds: Double) -> Bool {
        seconds <= position
    }
}

/// Keep the focus owners outside the clock. Only a scheduled file needs a tick.
struct TVChannelClock<Content: View>: View {
    let player: PlayerViewModel
    @ViewBuilder let content: (TVChannelTimeline?) -> Content

    var body: some View {
        if player.isLiveChannelPlayback {
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                content(TVChannelTimeline(player, at: clock.date))
            }
        } else {
            content(nil)
        }
    }
}

/// The focused and passive timelines share the same live point. A player can
/// have bytes from the rest of the file buffered, but they have yet to air.
struct TVPlayerTimelineTrack: View {
    let viewModel: PlayerViewModel
    let progress: Double
    let width: CGFloat
    let height: CGFloat
    let trackOpacity: Double
    var playedOpacity: Double = 1
    var markerOpacity: Double? = nil
    var isScrubbing = false

    var body: some View {
        TVChannelClock(player: viewModel) { channel in
            let limit = channel?.fraction(of: viewModel.duration) ?? 1
            let played = min(progress, limit)
            let buffered = max(0, min(viewModel.bufferedEndFraction, limit) - played)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(channel == nil ? trackOpacity : 0.12))
                    .frame(width: width, height: height)
                if channel != nil {
                    Capsule().fill(Color.white.opacity(trackOpacity))
                        .frame(width: width * limit, height: height)
                }
                Capsule().fill(Color.white.opacity(playedOpacity))
                    .frame(width: width * played, height: height)
                if buffered > 0 {
                    Capsule().fill(Color.white.opacity(0.28))
                        .frame(width: width * buffered, height: height)
                        .offset(x: width * played)
                }
                if let markerOpacity {
                    PlayerMarkerBands(
                        timeline: viewModel.markerTimeline, duration: viewModel.duration,
                        width: width, height: height, opacity: markerOpacity
                    )
                }
                if markerOpacity != nil, viewModel.duration > 0 {
                    let chapters = viewModel.chapters
                    let duration = viewModel.duration
                    let thickness: CGFloat = isScrubbing ? 4 : 3
                    // One drawing, however many chapters there are.
                    Canvas { context, size in
                        for chapter in chapters {
                            let fraction = min(max(chapter.time / duration, 0), 1)
                            guard fraction > 0.001 else { continue }
                            let opacity = channel?.hasAired(chapter.time) == false ? 0.28 : 0.85
                            context.fill(
                                Path(CGRect(x: size.width * fraction - 1, y: 0, width: thickness, height: size.height)),
                                with: .color(.white.opacity(opacity))
                            )
                        }
                    }
                    .frame(width: width, height: height + 14)
                    .accessibilityHidden(true)
                }
                if channel != nil, viewModel.duration > 0 {
                    // Extend past the focused puck even when it is at the edge.
                    Capsule()
                        .fill(.red)
                        .frame(width: 5, height: markerOpacity == nil ? 20 : 54)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .offset(x: width * limit - 2.5)
                }
            }
        }
    }
}

/// Glass-capsule scrubber inspired by Infuse / the Apple TV app. Left/right
/// presses route through `PlayerViewModel.skipBackward` / `skipForward`,
/// which own a trailing-edge debounce — rapid presses coalesce into one
/// seek fired after the user stops pressing. Select commits the in-flight
/// preview immediately. In explicit timeline-scrub mode, Select starts and
/// commits the preview; opening a player menu abandons the preview.
/// Chapter ticks sit on the bar while the footer below the timeline owns the
/// current-time readout.
struct TVPlayerScrubber: View {
    let viewModel: PlayerViewModel
    @FocusState.Binding var isFocused: Bool
    let onExitWhenIdle: () -> Void

    /// Explicit timeline-scrub mode (Select on the puck). Owned by the shell
    /// so it can drop the transport row out of the focus graph while the
    /// scrub is modal — otherwise a Down press/swipe moves focus there
    /// natively, before `onMoveCommand` ever fires.
    @Binding var isTimelineScrubbing: Bool

    /// Resume on commit only if the viewer was playing or resuming on entry.
    @State private var resumePlaybackAfterTimelineSelection = false

    /// When true, blurring the scrubber cancels the in-progress scrub rather
    /// than committing it. The shell flips this on before opening a sheet so
    /// the focus-lost path doesn't turn into an accidental seek.
    var cancelOnBlur: Bool = false

    /// Click and swipe steps follow the profile's video intervals (10/30 on
    /// servers without them). Hold-to-scrub keeps its own ramp.
    private var scrubBackwardStep: Double { Double(viewModel.skipIntervals.backward) }
    private var scrubForwardStep: Double { Double(viewModel.skipIntervals.forward) }
    private static let timelineAutoSeekTickNanos: UInt64 = 100_000_000
    private static let timelineAutoSeekBaseStep: Double = 2
    @State private var timelineAutoSeekRate = 0
    /// This hold paused a resume that was still landing; leaving the hold
    /// without a commit gives it back, since a hold never pauses otherwise.
    @State private var holdPausedPendingResume = false
    /// The viewer's command count when that hold paused; a newer Play or
    /// Pause (Now Playing, SiloControl) supersedes the held resume.
    @State private var holdPausedAtCommandCount: UInt64 = 0
    @State private var timelineAutoSeekTask: Task<Void, Never>?

    /// Trackpad-drag scrubbing. Translation from one full edge-to-edge swipe
    /// on the Siri Remote surface is ~1000pt, so this maps a full swipe to
    /// roughly 8% of the timeline — a light drag lands within seconds of
    /// where it started instead of jumping minutes.
    private static let panPointsForFullTimeline: CGFloat = 12000
    /// Accumulated translation required before a drag starts moving the
    /// playhead; the finger contact from a d-pad click always jitters a few
    /// points and must not nudge the preview.
    private static let panDeadzone: CGFloat = 12
    @State private var isPanScrubbing = false
    @State private var panEngaged = false
    /// When an engaged drag last ended. Move commands from the same swipe can
    /// arrive just after the pan ends and must not step a full interval.
    @State private var panEndedAt: ContinuousClock.Instant?
    private static let panTrailingMoveWindow: Duration = .milliseconds(150)
    @State private var panAccumulated: CGFloat = 0
    /// Distinguishes entering/exiting timeline mode from a real seek. A
    /// Select-only round trip should resume the paused pipeline in place.
    @State private var hasTimelineSelectionMoved = false

    // Visual metrics pulled out as compile-time constants so layout doesn't
    // re-evaluate them each pass. Chapter ticks rely on `trackHeight` so the
    // track and ticks stay visually aligned.
    private static let barHeight: CGFloat = 7
    private static let focusedBarHeight: CGFloat = 12
    private static let activeBarHeight: CGFloat = 16
    private static let puckSize: CGFloat = 36
    private static let activePuckSize: CGFloat = 42
    /// Reserved vertical footprint for the largest focused puck/ticks so
    /// focus state cannot resize the transport stack.
    private static let trackStackHeight: CGFloat = 56

    /// Playhead fraction as rendered on the bar — reflects the scrub preview
    /// while scrubbing so the white fill tracks the user's nudges instead of
    /// the underlying playback position.
    private var progressFraction: Double {
        guard viewModel.duration > 0 else { return 0 }
        let t = viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
        return min(max(t / viewModel.duration, 0), 1)
    }

    private var displayTime: Double {
        viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
    }

    var body: some View {
        // Plain `.focusable(true)` rather than a `Button`: tvOS's built-in
        // button styles (.plain/.card/.borderless) all render a full-bounds
        // "focused surface" that inflated the scrubber into a full-width
        // white slab whenever focus arrived. `.focusEffectDisabled()`
        // doesn't suppress that surface because it belongs to the
        // ButtonStyle, not a separate focus effect. Using a bare focusable
        // view gives us the focus state without any system chrome. Select
        // press commits via `onTapGesture` — on tvOS the remote's Select
        // button delivers a tap to the focused view.
        barLayer
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if isTimelineAutoSeeking {
                    timelineAutoSeekChip
                        .offset(y: -34)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .focusable(!viewModel.isHUDPresented)
            .focused($isFocused)
            .onTapGesture { commitScrub() }
            .background {
                ZStack {
                    TVDirectionalPressGestureView(
                        isActive: isFocused && !viewModel.isHoldSeeking && timelineAutoSeekRate == 0,
                        onArrowTap: handleArrowTap,
                        onArrowHoldBegin: handleArrowHoldBegin
                    )
                    // Continuous trackpad drag while the puck is selected —
                    // Select enters timeline-scrub mode, then swipes stream
                    // through here instead of stepping by the skip interval per move
                    // command.
                    TVPanCaptureView(
                        isActive: isFocused && isTimelineScrubbing && !isTimelineAutoSeeking,
                        onPanBegan: {
                            isPanScrubbing = true
                            panEngaged = false
                            panAccumulated = 0
                        },
                        onPanChanged: handlePanChanged,
                        onPanEnded: {
                            isPanScrubbing = false
                            if panEngaged { panEndedAt = .now }
                        }
                    )
                }
                .frame(width: 1, height: 1)
            }
            .onChange(of: isFocused) { _, focused in
                // Gaining focus is not itself a scrub: the scrub series
                // starts on the first Left/Right press (via `skipBackward`
                // / `skipForward` which own the debounce). Blur only
                // matters when a series is in flight — commit or cancel
                // based on whether the shell asked us to abandon.
                if !focused, viewModel.isScrubbing {
                    if isTimelineScrubbing {
                        dropTimelineScrub()
                    } else if cancelOnBlur {
                        viewModel.cancelScrub()
                    } else {
                        viewModel.endScrub()
                    }
                }
            }
            .onChange(of: isTimelineScrubbing) { _, scrubbing in
                if scrubbing {
                    hasTimelineSelectionMoved = false
                } else {
                    // The shell can end the session itself (playback
                    // resuming from outside the scrubber); a held Left/Right
                    // must not keep stepping a preview that is gone.
                    stopTimelineAutoSeek()
                    resumePlaybackAfterTimelineSelection = false
                    holdPausedPendingResume = false
                }
            }
            // A hold keeps playback running, so the item can end and the
            // end-of-playback screen replace the controls mid-hold. The
            // hold's timer is this view's own: left running, it would keep
            // moving the preview under every later skip.
            .onDisappear { stopTimelineAutoSeek() }
            .onMoveCommand(perform: handleMove)
            .onExitCommand {
                if isTimelineScrubbing || viewModel.isScrubbing {
                    cancelTimelineScrub()
                } else {
                    onExitWhenIdle()
                }
            }
            .accessibilityElement()
            .accessibilityLabel(Text(.playerControlsScrubber))
            .accessibilityValue(Text(PlayerTimeFormatter.formatHMS(displayTime)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: handleArrowTap(.right)
                case .decrement: handleArrowTap(.left)
                @unknown default: break
                }
            }
    }

    // MARK: - Bar

    private var barLayer: some View {
        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                // Full white only with focus, so the bar reads as lit or not
                // from across a room.
                TVPlayerTimelineTrack(
                    viewModel: viewModel, progress: progressFraction, width: width,
                    height: trackHeight, trackOpacity: isTimelineScrubbing ? 0.48 : isFocused ? 0.35 : 0.24,
                    playedOpacity: isFocused ? 1 : 0.7,
                    markerOpacity: isTimelineScrubbing || isFocused ? 0.45 : 0.34,
                    isScrubbing: isTimelineScrubbing
                )

                // Always there: white on gray alone is hard to read from the
                // couch. It is small until the timeline has focus.
                puck(barWidth: width)
            }
            .frame(height: Self.trackStackHeight, alignment: .center)
        }
        .frame(height: Self.trackStackHeight)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        // Deliberately no animation on `progressFraction` — it animated every
        // tick of the playhead AND every transition between scrub preview and
        // live position, which turned any state drift (keyframe snapping,
        // filter-release handoff) into a visible 100 ms slide. With it
        // removed, normal playback ticks step forward discretely (at the
        // periodic observer's cadence) and seek commits snap cleanly.
    }

    private func puck(barWidth: CGFloat) -> some View {
        let size = isTimelineScrubbing ? Self.activePuckSize : isFocused ? Self.puckSize : TVPlayerMetrics.restingPuck
        return Circle()
            .fill(Color.white)
            .frame(width: size, height: size)
            .overlay(
                Circle().stroke(Color.white.opacity(isTimelineScrubbing ? 0.55 : 0), lineWidth: 8)
            )
            .offset(x: barWidth * progressFraction - size / 2)
    }

    private var trackHeight: CGFloat {
        if isTimelineScrubbing { return Self.activeBarHeight }
        return isFocused ? Self.focusedBarHeight : Self.barHeight
    }

    private var isTimelineAutoSeeking: Bool {
        timelineAutoSeekRate != 0
    }

    private var timelineAutoSeekChip: some View {
        HStack(spacing: 7) {
            Image(systemName: timelineAutoSeekRate < 0 ? "backward.fill" : "forward.fill")
                .font(.system(size: 13, weight: .bold))
            Text(verbatim: LocaleFormat.localized("\(abs(timelineAutoSeekRate))") + "x")
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule(style: .continuous).fill(.white))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: timelineAutoSeekRate)
    }

    // MARK: - Input

    private func handleArrowTap(_ direction: TVPressCaptureView.ArrowDirection) {
        if isTimelineAutoSeeking {
            switch direction {
            case .left:
                adjustTimelineAutoSeekRate(delta: -1)
            case .right:
                adjustTimelineAutoSeekRate(delta: 1)
            case .up, .down:
                break
            }
            return
        }

        switch direction {
        case .left:
            if isTimelineScrubbing {
                stepTimeline(by: -scrubBackwardStep)
            } else if viewModel.isLiveChannelPlayback, viewModel.timelinePosition < 1 {
                viewModel.showTimelineNote(.tvPlayerRewindUnavailable)
            } else {
                viewModel.skipBackward(scrubBackwardStep)
            }
        case .right:
            if isTimelineScrubbing {
                stepTimeline(by: scrubForwardStep)
            } else if viewModel.isLiveChannelPlayback, !liveChannelCanSkipForward(viewModel) {
                viewModel.showTimelineNote(.tvPlayerLive)
            } else {
                viewModel.skipForward(scrubForwardStep)
            }
        case .up, .down:
            break
        }
    }

    private func handleArrowHoldBegin(_ direction: TVPressCaptureView.ArrowDirection) {
        switch direction {
        case .left:
            beginTimelineAutoSeek(direction: -1)
        case .right:
            beginTimelineAutoSeek(direction: 1)
        case .up, .down:
            break
        }
    }

    private func beginTimelineHoldIfNeeded() {
        guard !isTimelineScrubbing else { return }
        guard viewModel.duration > 0 else { return }
        // A hold keeps a playing player running, but a resume still landing
        // its seek would cancel the scrub when it lands: hold it here and
        // give it back on commit, as Select does. Only when the scrub can
        // open (`beginScrub` refuses a member who can't seek), and never in a
        // watch party, where the pause and its give-back would go to the
        // whole room and room commands don't reach this hold's bookkeeping.
        let resumePending = viewModel.isResumePending && viewModel.canRequestSeek
            && !viewModel.isWatchPartyPlayback
        // A program that came up paused plays from the place chosen in it.
        resumePlaybackAfterTimelineSelection = viewModel.isPlaying || resumePending
            || viewModel.liveChannelCameUpPaused
        if resumePending { viewModel.pauseForTimelineSelection() }
        holdPausedPendingResume = resumePending
        holdPausedAtCommandCount = viewModel.viewerTransportCommandCount
        let base = viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
        viewModel.beginScrub(fraction: min(max(base / viewModel.duration, 0), 1))
        isTimelineScrubbing = true
    }

    private func beginTimelineAutoSeek(direction: Int) {
        beginTimelineHoldIfNeeded()
        timelineAutoSeekRate = direction < 0 ? -1 : 1
        startTimelineAutoSeekTask()
    }

    private func startTimelineAutoSeekTask() {
        timelineAutoSeekTask?.cancel()
        timelineAutoSeekTask = Task { @MainActor in
            while !Task.isCancelled {
                let rate = timelineAutoSeekRate
                if rate == 0 { break }
                stepTimeline(by: Self.timelineAutoSeekBaseStep * Double(rate))
                try? await Task.sleep(nanoseconds: Self.timelineAutoSeekTickNanos)
            }
        }
    }

    private func adjustTimelineAutoSeekRate(delta: Int) {
        guard isTimelineAutoSeeking else { return }
        guard let currentIdx = PlayerViewModel.seekRates.firstIndex(of: timelineAutoSeekRate) else { return }
        let newIdx = max(0, min(PlayerViewModel.seekRates.count - 1, currentIdx + delta))
        timelineAutoSeekRate = PlayerViewModel.seekRates[newIdx]
    }

    private func stopTimelineAutoSeek() {
        timelineAutoSeekTask?.cancel()
        timelineAutoSeekTask = nil
        timelineAutoSeekRate = 0
    }

    private func cancelTimelineScrub() {
        guard isTimelineScrubbing || viewModel.isScrubbing else { return }
        dropTimelineScrub()
    }

    /// Ends the scrub without seeking. A hold that paused a landing resume
    /// gives that resume back, as a hold over playback leaves it running.
    private func dropTimelineScrub() {
        let givesBackResume = holdPausedPendingResume
            && viewModel.viewerTransportCommandCount == holdPausedAtCommandCount
        holdPausedPendingResume = false
        stopTimelineAutoSeek()
        isTimelineScrubbing = false
        resumePlaybackAfterTimelineSelection = false
        if givesBackResume {
            viewModel.endScrub(resumePlayback: true, shouldSeek: false)
        } else {
            viewModel.cancelScrub()
        }
    }

    /// Select on an in-flight scrub commits the preview immediately instead
    /// of waiting for the debounce to fire.
    private func commitScrub() {
        if isTimelineScrubbing || viewModel.isScrubbing {
            let resumesPlayback = isTimelineScrubbing && resumePlaybackAfterTimelineSelection
            let shouldSeek = !isTimelineScrubbing || hasTimelineSelectionMoved
            stopTimelineAutoSeek()
            isTimelineScrubbing = false
            resumePlaybackAfterTimelineSelection = false
            holdPausedPendingResume = false
            viewModel.endScrub(resumePlayback: resumesPlayback, shouldSeek: shouldSeek)
        } else {
            guard viewModel.duration > 0, let resumesPlayback = viewModel.openTimelineSelection() else { return }
            resumePlaybackAfterTimelineSelection = resumesPlayback
            isTimelineScrubbing = true
        }
    }

    /// Continuous trackpad drag: translation maps linearly onto the
    /// timeline. A deadzone filters out the contact jitter from clicks; once
    /// crossed, every subsequent delta moves the preview directly.
    private func handlePanChanged(_ deltaX: CGFloat) {
        guard isTimelineScrubbing, viewModel.duration > 0 else { return }
        if !panEngaged {
            panAccumulated += deltaX
            guard abs(panAccumulated) >= Self.panDeadzone else { return }
            panEngaged = true
        }
        let base = viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
        let deltaSeconds = Double(deltaX / Self.panPointsForFullTimeline) * viewModel.duration
        let target = min(max(base + deltaSeconds, 0), viewModel.duration)
        if target != base {
            hasTimelineSelectionMoved = true
        }
        viewModel.updateScrub(fraction: target / viewModel.duration)
    }

    private func handleMove(_ direction: MoveCommandDirection) {
        // While a trackpad drag is in flight the same swipe also surfaces
        // here as discrete left/right move commands — the pan owns the
        // playhead, so the fixed-step path must stay quiet.
        let panJustEnded = panEndedAt.map { ContinuousClock.now - $0 < Self.panTrailingMoveWindow } ?? false
        let panOwnsTimeline = (isPanScrubbing || panJustEnded) && isTimelineScrubbing && !isTimelineAutoSeeking
        switch direction {
        case .left:
            guard viewModel.duration > 0 else { return }
            if isTimelineAutoSeeking {
                adjustTimelineAutoSeekRate(delta: -1)
            } else if isTimelineScrubbing, !panOwnsTimeline {
                stepTimeline(by: -scrubBackwardStep)
            }
        case .right:
            guard viewModel.duration > 0 else { return }
            if isTimelineAutoSeeking {
                adjustTimelineAutoSeekRate(delta: 1)
            } else if isTimelineScrubbing, !panOwnsTimeline {
                stepTimeline(by: scrubForwardStep)
            }
        case .up, .down:
            // Native focus moves between the timeline and the transport row.
            break
        @unknown default:
            break
        }
    }

    private func stepTimeline(by delta: Double) {
        let base = viewModel.isScrubbing ? viewModel.scrubPreviewTime : viewModel.currentTime
        let target = min(max(base + delta, 0), viewModel.duration)
        if target != base {
            hasTimelineSelectionMoved = true
        }
        viewModel.updateScrub(fraction: target / viewModel.duration)
    }
}
#endif
