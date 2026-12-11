import SwiftUI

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
    @State private var scrubTime: Double?
    #if os(tvOS)
    @FocusState private var isFocused: Bool
    /// Commits the preview once the presses stop.
    @State private var commitTask: Task<Void, Never>?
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
        .animation(.easeOut(duration: 0.15), value: trackHeight)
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
