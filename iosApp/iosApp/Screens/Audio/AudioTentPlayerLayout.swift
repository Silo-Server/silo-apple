#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Tent Mode / Folded Landscape Nightstand Stage (Option A)

/// StandBy-inspired nightstand audiobook stage for Tent Mode (`678 x 466pt`):
/// oversized cover on the left, high-contrast metadata + sleep badge on the
/// right, and chunky low-mounted 3-button transport positioned near the table
/// edge so taps never tip the tented phone.
struct TentAudioPlayerLayout: View {
    let player: AudioPlayerViewModel
    var isPreparing = false
    let onShowChapters: () -> Void
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private func coverSide(for size: CGSize) -> CGFloat {
        let byHeight = size.height * 0.72
        let byWidth = size.width * 0.36
        return min(max(min(byHeight, byWidth), 184), 296)
    }

    var body: some View {
        GeometryReader { proxy in
            let side = coverSide(for: proxy.size)
            HStack(spacing: 24) {
                VStack {
                    Spacer(minLength: 0)
                    AudioPlayerCover(player: player, cornerRadius: 22, shadowRadius: 28, shadowOpacity: 0.6, restingScale: 0.94)
                        .frame(width: side, height: side)
                    Spacer(minLength: 0)
                }

            VStack(alignment: .leading, spacing: 0) {
                topUtilityRow

                Spacer(minLength: 8)

                AudioPlayerTitleBlock(
                    player: player,
                    alignment: .leading,
                    spacing: 5,
                    titleFont: .title2.weight(.bold),
                    chapterFont: .subheadline.weight(.semibold)
                )

                Spacer(minLength: 10)

                VStack(spacing: 16) {
                    AudioScrubberSection(player: player)
                        .mediaLayoutDirection()

                    antiTipTransport
                        .mediaLayoutDirection()
                }
                .audioPlayerPreparing(isPreparing)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        }
    }

    private var topUtilityRow: some View {
        HStack(spacing: 8) {
            Menu {
                AudioSleepMenuContent(player: player)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: player.sleepTimer.isActive ? "moon.fill" : "moon")
                        .font(.footnote.weight(.semibold))
                    if player.sleepTimer.isActive {
                        Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(player.sleepTimer.isActive ? player.palette.accent : Color.siloOnSurface)
                .padding(.horizontal, player.sleepTimer.isActive ? 12 : 0)
                .frame(minWidth: 40, minHeight: 40)
                .siloGlass(in: Capsule())
                .contentShape(Capsule())
            }
            .accessibilityLabel(Text(.audiobookSleepTimerTitle))

            Menu {
                AudioSpeedMenuContent(player: player, locale: locale)
            } label: {
                Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(player.playbackRate != 1.0 ? player.palette.accent : Color.siloOnSurface)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .siloGlass(in: Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel(Text(.audiobookSpeedTitle))

            Spacer(minLength: 0)

            if !player.chapters.isEmpty {
                Button(action: onShowChapters) {
                    Image(systemName: "list.bullet")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .frame(width: 40, height: 40)
                        .siloGlass(in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel(Text(.audiobookChaptersOpen))
            }

            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
    }

    /// Chunky 3-button transport anchored low so nightstand taps press into
    /// the surface instead of tipping the tented phone.
    private var antiTipTransport: some View {
        HStack(spacing: 24) {
            Button {
                player.skipBackward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 58, height: 58)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward))

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(player.palette.accent)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 32, weight: .heavy))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                }
                .frame(width: 82, height: 82)
                .shadow(color: player.palette.accent.opacity(0.4), radius: 18, y: 6)
            }
            .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

            Button {
                player.skipForward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: player.skipIntervals.forward))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 58, height: 58)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }
}
#endif
