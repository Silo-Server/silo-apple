import SwiftUI
#if os(tvOS)
import UIKit
#endif

/// Slim PlexAmp-style progress bar with chapter tick marks, an
/// accent-gradient fill, and drag-to-scrub on touch platforms. Time
/// labels show elapsed and speed-adjusted remaining time; while scrubbing they
/// preview the drag target.
///
/// On Apple TV the bar is one focus target (a composite control, see
/// `docs/tvos-focus.md`): Left and Right move the preview, and Select, or a
/// short pause, jumps there. Menu drops the preview. Up and Down stay with
/// the focus engine.
struct AudioScrubberSection: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubTime: Double?
    #if os(tvOS)
    @FocusState private var isFocused: Bool
    /// Commits the preview once the presses stop.
    @State private var commitTask: Task<Void, Never>?
    /// Deduplicates a touch-surface swipe if `onMoveCommand` also fires in the
    /// same gesture window.
    @State private var lastScrubStepAt: ContinuousClock.Instant?
    #endif

    private var displayedTime: Double {
        scrubTime ?? player.currentTime
    }

    private var speedAdjustedRemaining: Double {
        AudioPlaybackTimeline.speedAdjustedDuration(
            max(0, player.duration - displayedTime),
            rate: player.playbackRate
        )
    }

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(displayedTime / player.duration, 0), 1)
    }

    private var trackOpacity: Double {
        #if os(tvOS)
        isFocused ? 0.28 : 0.16
        #else
        0.16
        #endif
    }

    private var trackHeight: CGFloat {
        #if os(tvOS)
        isFocused ? 16 : 10
        #else
        scrubTime == nil ? 6 : 10
        #endif
    }

    var body: some View {
        VStack(spacing: 10) {
            track

            HStack {
                Text(verbatim: PlayerTimeFormatter.formatHMS(displayedTime, locale: locale))
                Spacer()
                Text(verbatim: "-" + PlayerTimeFormatter.formatHMS(speedAdjustedRemaining, locale: locale))
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.audiobookPlayerPlaybackPosition))
        .accessibilityValue(Text(.playerProgressPositionState(
            PlayerTimeFormatter.formatHMS(displayedTime, locale: locale),
            PlayerTimeFormatter.formatHMS(player.duration, locale: locale)
        )))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skipForward()
            case .decrement: player.skipBackward()
            @unknown default: break
            }
        }
        #if os(tvOS)
        .background {
            TVAudioScrubSwipeCapture(isActive: isFocused) { direction in
                moveScrub(direction)
            }
        }
        .focusable(true)
        .focused($isFocused)
        // The bar draws its own focus: it grows and its fill brightens.
        .focusEffectDisabled()
        .onMoveCommand(perform: moveScrub)
        .onTapGesture(perform: commitScrub)
        .onExitCommand(perform: scrubTime == nil ? nil : cancelScrub)
        .onChange(of: isFocused) { _, focused in
            if !focused { commitScrub() }
        }
        .onDisappear { commitTask?.cancel() }
        #endif
    }

    #if os(tvOS)
    /// About a hundred presses cross the book, at least ten seconds and at
    /// most a minute each.
    private var scrubStep: Double {
        min(max(player.duration / 100, 10), 60)
    }

    private func moveScrub(_ direction: MoveCommandDirection) {
        guard player.duration > 0 else { return }
        let sign: Double
        switch direction {
        case .left: sign = -1
        case .right: sign = 1
        default: return
        }
        let now = ContinuousClock.now
        if let last = lastScrubStepAt, now - last < .milliseconds(60) {
            return
        }
        lastScrubStepAt = now
        let start = scrubTime ?? player.currentTime
        scrubTime = min(max(start + sign * scrubStep, 0), player.duration)
        commitTask?.cancel()
        commitTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            commitScrub()
        }
    }

    private func commitScrub() {
        commitTask?.cancel()
        commitTask = nil
        guard let scrubTime else { return }
        self.scrubTime = nil
        player.seek(to: scrubTime)
    }

    private func cancelScrub() {
        commitTask?.cancel()
        commitTask = nil
        scrubTime = nil
    }
    #endif

    private var track: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(trackOpacity))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                player.palette.accent.opacity(0.75),
                                player.palette.accent,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(
                        width: max(trackHeight, geo.size.width * fraction),
                        height: trackHeight
                    )

                chapterTicks(width: geo.size.width)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            #if !os(tvOS)
            .contentShape(Rectangle())
            .gesture(scrubGesture(trackWidth: geo.size.width))
            .scrubTickFeedback(tickTimes: chapterTickTimes, scrubTime: scrubTime)
            #endif
        }
        .frame(height: 30)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: trackHeight)
    }

    /// The first chapter opens the book, so it gets no tick mark.
    private var tickedChapters: ArraySlice<AudioPlaybackChapter> {
        player.chapters.dropFirst()
    }

    @ViewBuilder
    private func chapterTicks(width: CGFloat) -> some View {
        if player.duration > 0 {
            ForEach(tickedChapters) { chapter in
                Rectangle()
                    .fill(.black.opacity(0.45))
                    .frame(width: 1.5, height: trackHeight)
                    .offset(x: width * (chapter.startSeconds / player.duration))
            }
        }
    }

    #if !os(tvOS)
    private var chapterTickTimes: [Double] {
        tickedChapters.map(\.startSeconds)
    }

    private func scrubGesture(trackWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard player.duration > 0, trackWidth > 0 else { return }
                let fraction = min(max(value.location.x / trackWidth, 0), 1)
                scrubTime = fraction * player.duration
            }
            .onEnded { _ in
                if let scrubTime {
                    player.seek(to: scrubTime)
                }
                scrubTime = nil
            }
    }
    #endif
}

#if os(tvOS)
/// Window-level Siri Remote touch-surface horizontal swipe bridge active only
/// while `AudioScrubberSection` owns focus. `onMoveCommand` ignores touch-surface
/// swipes when no native horizontal focus destination exists (see
/// `docs/tvos-focus.md`), so this forwards indirect Left/Right swipes through
/// the scrubber's preview/commit/cancel flow.
private struct TVAudioScrubSwipeCapture: UIViewRepresentable {
    let isActive: Bool
    let onSwipe: (MoveCommandDirection) -> Void

    func makeUIView(context: Context) -> SwipeCaptureView {
        let view = SwipeCaptureView()
        view.isActive = isActive
        view.onSwipe = onSwipe
        return view
    }

    func updateUIView(_ uiView: SwipeCaptureView, context: Context) {
        uiView.isActive = isActive
        uiView.onSwipe = onSwipe
    }

    static func dismantleUIView(_ uiView: SwipeCaptureView, coordinator: ()) {
        uiView.detach()
    }

    final class SwipeCaptureView: UIView {
        var isActive = false {
            didSet { updateRecognizers() }
        }
        var onSwipe: (MoveCommandDirection) -> Void = { _ in }

        private weak var attachedWindow: UIWindow?
        private lazy var leftSwipe = makeSwipeRecognizer(.left)
        private lazy var rightSwipe = makeSwipeRecognizer(.right)

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            if let window {
                attachedWindow = window
                window.addGestureRecognizer(leftSwipe)
                window.addGestureRecognizer(rightSwipe)
                updateRecognizers()
            }
        }

        private func makeSwipeRecognizer(_ direction: UISwipeGestureRecognizer.Direction) -> UISwipeGestureRecognizer {
            let recognizer = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
            recognizer.direction = direction
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            recognizer.isEnabled = false
            return recognizer
        }

        private func updateRecognizers() {
            let enabled = isActive && attachedWindow != nil
            leftSwipe.isEnabled = enabled
            rightSwipe.isEnabled = enabled
        }

        func detach() {
            if let window = attachedWindow {
                window.removeGestureRecognizer(leftSwipe)
                window.removeGestureRecognizer(rightSwipe)
                attachedWindow = nil
            }
        }

        @objc private func handleSwipe(_ recognizer: UISwipeGestureRecognizer) {
            guard isActive, recognizer.state == .ended else { return }
            switch recognizer.direction {
            case .left: onSwipe(.left)
            case .right: onSwipe(.right)
            default: break
            }
        }
    }
}
#endif
