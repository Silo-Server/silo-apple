#if os(tvOS)
import SwiftUI

/// Top-trailing card that shows an audiobook is still playing after Back
/// closed its full player. Apple TV has no mini player, so without it the
/// book kept playing with nothing on screen, and the remote's Play/Pause
/// button seemed to do nothing. The card follows Play/Pause at once.
///
/// It never takes focus, so the shell's focus graph is unchanged
/// (docs/tvos-focus.md). The book's page reopens the player.
struct TVAudiobookNowPlayingIndicator: View {
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let player = audioStore.player
        let state: LocalizedStringResource = player.isPlaying ? .detailNowPlaying : .playerStatsPhasePaused
        let isVisible = player.hasActiveSession && !audioStore.isShowingFullPlayer
        ZStack {
            if isVisible {
                card(player: player, state: state)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.normalDuration), value: isVisible)
    }

    private func card(player: AudioPlayerViewModel, state: LocalizedStringResource) -> some View {
        HStack(spacing: 18) {
            AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 10)
                .frame(width: 64, height: 64)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .symbolEffect(
                            .variableColor.iterative,
                            options: .repeating,
                            isActive: player.isPlaying && !reduceMotion
                        )
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 26)
                    Text(state)
                        .contentTransition(.opacity)
                }
                .font(.siloSmall.weight(.semibold))
                // Paused stays as bright as the title: after a Play/Pause press
                // the state is what the viewer looks for.
                .foregroundStyle(player.isPlaying ? player.palette.accent : Color.siloOnSurface)

                Text(player.title)
                    .font(.siloCaption.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
            }
            .frame(maxWidth: 300, alignment: .leading)
        }
        .padding(.leading, 12)
        .padding(.trailing, 22)
        .padding(.vertical, 12)
        .modifier(TVSkylinePanelChrome(cornerRadius: 18))
        .overlay(alignment: .bottom) {
            TVAudiobookIndicatorProgress(player: player)
                .padding(.horizontal, 18)
                .padding(.bottom, 1)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration), value: player.isPlaying)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.audiobookMiniPlayerNowPlaying(player.title)))
        .accessibilityValue(Text(state))
    }
}

/// Book progress along the card's bottom edge. A separate view so only it
/// re-renders on each playhead tick.
private struct TVAudiobookIndicatorProgress: View {
    let player: AudioPlayerViewModel

    private var fraction: CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(max(player.currentTime / player.duration, 0), 1))
    }

    var body: some View {
        // A faint track shows the line is progress even a few seconds in.
        Capsule()
            .fill(Color.white.opacity(0.14))
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(player.palette.accent)
                    .scaleEffect(x: fraction, y: 1, anchor: .leading)
            }
            .frame(height: 3)
            .mediaLayoutDirection()
    }
}
#endif
