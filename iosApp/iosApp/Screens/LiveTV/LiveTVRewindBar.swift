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
/// How far a live channel can be rewound, and where the viewer is in it. It
/// answers the remote as the bar of the film player does: Left and Right go
/// back and forth, a hold runs on, and Select picks a place by swiping.
struct LiveTVRewindBar: View {
    let stream: LiveTVStreamPlayer
    let focus: FocusState<String?>.Binding
    /// Only Select or Back leads on from here.
    @Binding var scrubbing: Bool
    /// Keeps the controls up.
    let onInteraction: () -> Void
    @State private var scrub: LiveTVScrub?
    @State private var panned: CGFloat = 0
    @State private var labelWidth: CGFloat = 0
    @Environment(\.locale) private var locale

    /// As in the film player: a swipe across the remote moves about 8%.
    private static let panPointsForWholeBar: CGFloat = 12_000
    /// A click moves the finger a little too.
    private static let panDeadzone: CGFloat = 12
    private static let height: CGFloat = 56

    private var isFocused: Bool { focus.wrappedValue == "rewind" }

    var body: some View {
        if let rewind = stream.rewind {
            bar(rewind)
                .contentShape(Rectangle())
                .focusable()
                .focused(focus, equals: "rewind")
                .focusEffectDisabled()
                .onTapGesture(perform: select)
                .onExitCommand(perform: scrub == nil ? nil : { scrub = nil })
                .background {
                    ZStack {
                        TVDirectionalPressGestureView(isActive: isFocused, onArrowTap: click) { direction in
                            change { scrub, _ in scrub.run(direction == .left ? -1 : 1) }
                        }
                        TVPanCaptureView(
                            isActive: isFocused && scrub?.waitsForSelect == true && scrub?.speed == 0,
                            onPanBegan: { panned = 0 }, onPanChanged: pan
                        )
                    }
                    .frame(width: 1, height: 1)
                }
                .mediaLayoutDirection()
                .onChange(of: scrub) { _, scrub in
                    scrubbing = scrub?.waitsForSelect == true
                    onInteraction()
                }
                .onChange(of: isFocused) { _, focused in
                    guard !focused, let scrub else { return }
                    if scrub.waitsForSelect { self.scrub = nil } else { commit() }
                }
                .task(id: scrub) { await follow() }
                .onDisappear { scrubbing = false }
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
    }

    private func bar(_ rewind: LiveTVRewind) -> some View {
        let position = rewind.clamped(scrub?.target ?? rewind.position)
        let opened = scrub?.waitsForSelect == true
        let puck: CGFloat = opened ? 42 : 30
        return GeometryReader { proxy in
            let width = proxy.size.width
            let x = width * min(1, max(0, (position - rewind.start) / max(1, rewind.live - rewind.start)))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(isFocused ? 0.35 : 0.24)).frame(height: opened ? 12 : 7)
                Capsule().fill(.white).frame(width: x, height: opened ? 12 : 7)
                if isFocused {
                    Circle().fill(.white).frame(width: puck, height: puck)
                        .overlay(Circle().stroke(.white.opacity(opened ? 0.55 : 0), lineWidth: 8))
                        .shadow(color: .black.opacity(0.48), radius: 8, y: 3)
                        .offset(x: x - puck / 2)
                }
            }
            .frame(height: Self.height)
            .overlay(alignment: .topLeading) {
                if let scrub {
                    HStack(spacing: 8) {
                        if scrub.speed != 0 {
                            Image(systemName: scrub.speed < 0 ? "backward.fill" : "forward.fill")
                            Text(verbatim: LocaleFormat.localized("\(abs(scrub.speed))") + "x")
                        }
                        LiveTVLag.label(rewind.live - position)
                    }
                    .font(.caption.bold()).monospacedDigit()
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    // It can lie over the line about the next program.
                    .background(.white, in: Capsule())
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidth = $0 }
                    // Over the puck, and inside the bar at either end.
                    .offset(x: min(max(0, x - labelWidth / 2), max(0, width - labelWidth)), y: -40)
                }
            }
        }
        .frame(height: Self.height)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }

    /// Goes on from the place already picked, or from the picture.
    private func change(_ edit: (inout LiveTVScrub, LiveTVRewind) -> Void) {
        guard stream.phase == .playing, let rewind = stream.rewind else { return }
        var next = scrub ?? LiveTVScrub(at: rewind.position)
        edit(&next, rewind)
        scrub = next
    }

    private func click(_ direction: TVPressCaptureView.ArrowDirection) {
        let pair = SeekIntervalPreferences.shared.pair(for: .videoPlayer)
        change { scrub, rewind in
            if scrub.speed != 0 {
                scrub.changeSpeed(by: direction == .left ? -1 : 1)
            } else {
                scrub.move(by: direction == .left ? -Double(pair.backward) : Double(pair.forward), in: rewind)
            }
        }
    }

    private func pan(_ points: CGFloat) {
        let before = panned
        panned += points
        guard abs(panned) >= Self.panDeadzone || abs(before) >= Self.panDeadzone else { return }
        change { scrub, rewind in
            scrub.move(by: Double(points / Self.panPointsForWholeBar) * (rewind.live - rewind.start), in: rewind)
        }
    }

    private func select() {
        if scrub != nil { commit() } else { change { scrub, _ in scrub.waitsForSelect = true } }
    }

    private func commit() {
        guard let scrub else { return }
        self.scrub = nil
        guard stream.phase == .playing, let rewind = stream.rewind else { return }
        stream.seek(to: scrub.destination(in: rewind))
    }

    /// Runs again with every change, so clicks in a row make one seek.
    private func follow() async {
        guard let scrub, scrub.speed != 0 || !scrub.waitsForSelect else { return }
        do { try await Task.sleep(for: scrub.speed == 0 ? .milliseconds(600) : .milliseconds(100)) } catch { return }
        if scrub.speed == 0 { commit() } else { change { $0.move(by: 2 * Double($0.speed), in: $1) } }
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
