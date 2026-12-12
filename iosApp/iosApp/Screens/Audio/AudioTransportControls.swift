import SwiftUI

#if !os(tvOS)
/// Adaptive transport row with the oversized accent play button.
/// Drops chapter-skip buttons on narrow asymmetric fold panes (`< 286pt`)
/// so controls never clip or cross a physical hinge.
struct AudioTransportControls: View {
    enum Density: Equatable {
        case regular
        case compact
        case narrow
    }

    static let regularMinimumWidth: CGFloat = 382
    static let compactMinimumWidth: CGFloat = 286
    static let narrowMinimumWidth: CGFloat = 152

    static func minimumWidth(for density: Density) -> CGFloat {
        switch density {
        case .regular: regularMinimumWidth
        case .compact: compactMinimumWidth
        case .narrow: narrowMinimumWidth
        }
    }

    static func density(forPaneWidth width: CGFloat, preferCompactBelow: CGFloat = regularMinimumWidth) -> Density {
        if width < compactMinimumWidth {
            return .narrow
        }
        if width < max(preferCompactBelow, regularMinimumWidth) {
            return .compact
        }
        return .regular
    }

    let player: AudioPlayerViewModel
    let density: Density

    init(player: AudioPlayerViewModel, compact: Bool = false) {
        self.player = player
        self.density = compact ? .compact : .regular
    }

    init(player: AudioPlayerViewModel, density: Density) {
        self.player = player
        self.density = density
    }

    private var showsChapterButtons: Bool { density != .narrow }
    private var buttonSpacing: CGFloat {
        switch density {
        case .regular: 28
        case .compact: 14
        case .narrow: 12
        }
    }
    private var chapterButtonSize: CGFloat { density == .compact ? 38 : 44 }
    private var skipButtonSize: CGFloat {
        switch density {
        case .regular: 50
        case .compact: 42
        case .narrow: 36
        }
    }
    private var playButtonSize: CGFloat {
        switch density {
        case .regular: 82
        case .compact: 70
        case .narrow: 56
        }
    }
    private var playIconSize: CGFloat {
        switch density {
        case .regular: 32
        case .compact: 28
        case .narrow: 24
        }
    }

    var body: some View {
        HStack(spacing: buttonSpacing) {
            if showsChapterButtons {
                Button {
                    player.previousChapter()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title3)
                        .frame(width: chapterButtonSize, height: chapterButtonSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(.audiobookTransportPreviousChapter))
            }

            Button {
                player.skipBackward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    .font(density == .regular ? .title : .title2)
                    .frame(width: skipButtonSize, height: skipButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward))

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(player.palette.accent)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: playIconSize, weight: .heavy))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                }
                .frame(width: playButtonSize, height: playButtonSize)
                .shadow(color: player.palette.accent.opacity(0.35), radius: 16, y: 6)
            }
            .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

            Button {
                player.skipForward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: player.skipIntervals.forward))
                    .font(density == .regular ? .title : .title2)
                    .frame(width: skipButtonSize, height: skipButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))

            if showsChapterButtons {
                Button {
                    player.nextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                        .frame(width: chapterButtonSize, height: chapterButtonSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(.audiobookTransportNextChapter))
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
    }
}
#endif
