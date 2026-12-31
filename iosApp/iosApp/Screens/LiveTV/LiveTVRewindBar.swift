#if os(iOS) || os(tvOS)
import SwiftUI

private func spokenDuration(_ seconds: Double, locale: Locale) -> String {
    Duration.seconds(seconds.rounded()).formatted(
        .units(allowed: [.hours, .minutes, .seconds], width: .wide).locale(locale)
    )
}

#if os(iOS)
/// How far a live channel can be rewound, and where the viewer is in it.
/// Dragging seeks when the finger lifts.
struct LiveTVRewindBar: View {
    let stream: LiveTVStreamPlayer
    @State private var target: Double?
    @Environment(\.locale) private var locale

    var body: some View {
        if let rewind = stream.rewind {
            let position = rewind.clamped(target ?? rewind.position)
            let length = max(1, rewind.live - rewind.start)
            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.24))
                    Capsule().fill(.white).frame(width: width * min(1, max(0, (position - rewind.start) / length)))
                }
                .frame(height: target == nil ? 4 : 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { target = rewind.clamped(rewind.start + length * $0.location.x / width) }
                        .onEnded { _ in
                            if let target { stream.seek(to: target) }
                            target = nil
                        }
                )
            }
            .frame(height: 28)
            .overlay(alignment: .top) {
                if let target {
                    Text(.tvLiveAtPosition(PlayerTimeFormatter.formatHMS(rewind.live - target)))
                        .font(.caption.bold()).monospacedDigit()
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.76), in: Capsule())
                        .fixedSize()
                        .offset(y: -28)
                        .allowsHitTesting(false)
                }
            }
            .mediaLayoutDirection()
            .accessibilityElement()
            .accessibilityLabel(Text(.playerProgressPlaybackPosition))
            .accessibilityValue(rewind.isBehind
                ? Text(.tvLiveAtPosition(spokenDuration(rewind.behind, locale: locale))) : Text(.tvPlayerLive))
            .accessibilityAdjustableAction { direction in
                let step = SeekIntervalPreferences.shared.pair(for: .videoPlayer)
                switch direction {
                case .increment: stream.skip(by: Double(step.forward))
                case .decrement: stream.skip(by: -Double(step.backward))
                @unknown default: break
                }
            }
        }
    }
}

#else
/// The timeline of a live channel: its program, how far it can be rewound and
/// where the viewer is. With focus it answers the remote as the film player's does:
/// Left and Right go back and forth, a hold runs on, and Select picks a place
/// by swiping.
struct LiveTVTimeline: View {
    let store: LiveTVStore
    let scrubber: LiveTVScrubber
    /// Nil where the timeline only shows.
    var focus: FocusState<Bool>.Binding?
    /// Why the last press went no further.
    var note: LocalizedStringResource?
    /// A press went as far as it goes.
    var onLimit: (LocalizedStringResource) -> Void = { _ in }
    @State private var panned: CGFloat = 0
    @Environment(\.locale) private var locale

    /// As in the film player: a swipe across the remote moves about 8%.
    private static let panPointsForWholeBar: CGFloat = 12_000
    /// A click moves the finger a little too.
    private static let panDeadzone: CGFloat = 12
    private static let height: CGFloat = 56

    private var stream: LiveTVStreamPlayer { store.stream }
    private var isFocused: Bool { focus?.wrappedValue == true }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let now = store.serverNow
            let slot = stream.channel.flatMap { store.nowAndNext(for: $0.id).now }
            let program = slot.flatMap { $0.hasListing ? (start: $0.shownStart, end: $0.shownEnd) : nil }
            VStack(spacing: 0) {
                if let rewind = stream.rewind, stream.canSeek {
                    let span = LiveTVSpan(rewind, program: program, now: now, target: scrubber.scrub?.target)
                    if let focus { focusable(bar(rewind, span), rewind, focus) } else { bar(rewind, span) }
                    times(rewind, span, program: program, now: now)
                } else {
                    let share = program.map { liveTVProgress(start: $0.start, end: $0.end, now: now) } ?? 1
                    line { width in
                        let puck = TVPlayerMetrics.restingPuck
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white).frame(width: width * share, height: 8)
                            Circle().fill(.white).frame(width: puck, height: puck).offset(x: width * share - puck / 2)
                        }
                    }
                    times(nil, nil, program: program, now: now)
                }
            }
        }
        .mediaLayoutDirection()
    }

    private func focusable(_ bar: some View, _ rewind: LiveTVRewind, _ focus: FocusState<Bool>.Binding) -> some View {
        bar
            .contentShape(Rectangle())
            .focusable()
            .focused(focus)
            .focusEffectDisabled()
            .onTapGesture(perform: scrubber.select)
            .onExitCommand(perform: scrubber.waitsForSelect ? { scrubber.cancel() } : nil)
            .background {
                ZStack {
                    TVDirectionalPressGestureView(isActive: isFocused, onArrowTap: click, onArrowHoldBegin: scrubber.run)
                    TVPanCaptureView(
                        isActive: isFocused && scrubber.waitsForSelect && !scrubber.isRunning,
                        onPanBegan: { panned = 0 }, onPanChanged: pan
                    )
                }
                .frame(width: 1, height: 1)
            }
            .onChange(of: isFocused) { _, focused in
                guard !focused, scrubber.scrub != nil else { return }
                if scrubber.waitsForSelect { scrubber.cancel() } else { scrubber.commit() }
            }
            .accessibilityElement()
            .accessibilityLabel(Text(.playerProgressPlaybackPosition))
            .accessibilityValue(LiveTVLag.spoken(rewind, locale: locale))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: click(.right)
                case .decrement: click(.left)
                @unknown default: break
                }
            }
    }

    private func click(_ direction: TVPressCaptureView.ArrowDirection) {
        if !scrubber.isRunning, scrubber.scrub == nil, let limit = stream.limit(direction) { return onLimit(limit) }
        scrubber.click(direction)
    }

    private func pan(_ points: CGFloat) {
        let before = panned
        panned += points
        guard abs(panned) >= Self.panDeadzone || abs(before) >= Self.panDeadzone else { return }
        scrubber.move(byShare: Double(points / Self.panPointsForWholeBar))
    }

    private func line(@ViewBuilder _ fill: @escaping (CGFloat) -> some View) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3)).frame(height: 8)
                fill(proxy.size.width)
            }
            .frame(height: Self.height)
        }
        .frame(height: Self.height)
    }

    private func bar(_ rewind: LiveTVRewind, _ span: LiveTVSpan) -> some View {
        let opened = scrubber.waitsForSelect
        let thickness: CGFloat = isFocused || opened ? 14 : 8
        let puck: CGFloat = isFocused || opened ? 36 : TVPlayerMetrics.restingPuck
        return GeometryReader { proxy in
            let width = proxy.size.width
            let from = width * span.fraction(rewind.earliest)
            let live = width * span.fraction(rewind.live)
            let x = width * span.fraction(rewind.clamped(scrubber.scrub?.target ?? rewind.position))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3)).frame(height: thickness)
                // What can be rewound to.
                Rectangle().fill(.white.opacity(0.42)).frame(width: max(0, live - from), height: thickness).offset(x: from)
                Capsule().fill(.white).frame(width: max(0, x - from), height: thickness).offset(x: from)
                Capsule().fill(Color(red: 1, green: 0.29, blue: 0.31))
                    .frame(width: 6, height: Self.height)
                    .offset(x: live - 3)
                Circle().fill(.white).frame(width: puck, height: puck)
                    .overlay(Circle().stroke(.white.opacity(isFocused || opened ? 0.28 : 0), lineWidth: 7).padding(-3.5))
                    .offset(x: x - puck / 2)
            }
            .frame(height: Self.height)
        }
        .frame(height: Self.height)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    private func times(
        _ rewind: LiveTVRewind?, _ span: LiveTVSpan?, program: (start: Date, end: Date)?, now: Date
    ) -> some View {
        let format = store.format(locale: locale)
        func moment(_ position: Double) -> String {
            format.time(now.addingTimeInterval(position - (rewind?.live ?? position)))
        }
        return HStack(spacing: 22) {
            if let scrub = scrubber.scrub, let rewind {
                if scrub.speed != 0 {
                    Image(systemName: scrub.speed < 0 ? "backward.fill" : "forward.fill")
                    Text(verbatim: LocaleFormat.localized("\(abs(scrub.speed))") + "x")
                }
                Text(verbatim: moment(rewind.clamped(scrub.target)))
                LiveTVLag.label(rewind.live - rewind.clamped(scrub.target))
            } else {
                if let span { Text(verbatim: moment(span.start)) } else if let program { Text(verbatim: format.time(program.start)) }
                if let note {
                    Text(note)
                } else if let rewind, let span, span.fraction(rewind.earliest) > 0.015 {
                    Text(.tvPlayerRewindFrom(moment(rewind.earliest))).fontWeight(.medium).foregroundStyle(.white.opacity(0.76))
                }
            }
            Spacer(minLength: 0)
            if let program {
                Text(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: program.end, at: now))))
            }
        }
        .font(.system(size: 27, weight: .semibold))
        .foregroundStyle(.white)
        .monospacedDigit()
        .lineLimit(1)
    }
}

extension LiveTVStreamPlayer {
    /// Why Left or Right would go nowhere now.
    func limit(_ direction: TVPressCaptureView.ArrowDirection) -> LocalizedStringResource? {
        guard canSeek, phase == .playing, let rewind else { return .tvPlayerRewindUnavailable }
        if direction == .right { return behindLive ? nil : .tvPlayerLive }
        return rewind.position - rewind.earliest < 1 ? .tvPlayerRewindUnavailable : nil
    }
}

/// Whether the viewer is at live, and if not how far behind. It counts on in
/// a pause.
struct LiveTVLag: View {
    let stream: LiveTVStreamPlayer
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 10) {
            if stream.paused {
                Image(systemName: "pause.fill")
                Text(.playerStatsPhasePaused)
                if let rewind = stream.rewind { Self.label(rewind.behind).opacity(0.84) }
            } else if stream.behindLive, let rewind = stream.rewind {
                Self.label(rewind.behind)
            } else if stream.phase == .playing {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(.tvPlayerLive).textCase(.uppercase)
            }
        }
        .font(.caption.bold()).monospacedDigit().fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(stream.paused ? Text(.playerStatsPhasePaused) : Text(.tvPlayerLive))
        .accessibilityValue(stream.rewind.flatMap { $0.isBehind ? Self.spoken($0, locale: locale) : nil } ?? Text(verbatim: ""))
        .accessibilityHidden(stream.phase != .playing)
    }

    static func label(_ seconds: Double) -> Text { Text(.tvLiveAtPosition(PlayerTimeFormatter.formatHMS(seconds))) }

    static func spoken(_ rewind: LiveTVRewind, locale: Locale) -> Text {
        guard rewind.isBehind else { return Text(.tvPlayerLive) }
        return Text(.tvLiveAtPosition(spokenDuration(rewind.behind, locale: locale)))
    }
}
#endif

/// Back or forward by the profile's own interval, for either kind of channel.
struct LiveTVSkipButton: View {
    let stream: LiveTVStreamPlayer
    let direction: SeekDirection
    /// Keeps the controls around it up.
    var onPress: () -> Void = {}

    var body: some View {
        let pair = SeekIntervalPreferences.shared.pair(for: .videoPlayer)
        let seconds = direction == .backward ? pair.backward : pair.forward
        let idle = stream.phase != .playing || (direction == .forward && !stream.behindLive)
        Button {
            onPress()
            guard !idle else { return }
            stream.skip(by: direction == .backward ? -Double(seconds) : Double(seconds))
        } label: {
            Image(systemName: SeekIntervalLabel.symbolName(direction, seconds: seconds))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        #if os(tvOS)
        // A disabled button hands its highlight to the next one, in the
        // middle of a run of presses.
        .opacity(idle ? 0.5 : 1)
        #else
        .disabled(idle)
        #endif
        .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(direction, seconds: seconds))
    }
}
#endif
