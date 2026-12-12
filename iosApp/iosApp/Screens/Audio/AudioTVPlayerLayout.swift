import SwiftUI

#if os(tvOS)
struct TVPlayerLayout: View {
    let player: AudioPlayerViewModel
    let onShowChapters: () -> Void
    let onStop: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .center, spacing: 90) {
            AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 24)
                .frame(width: 620)
                .shadow(color: .black.opacity(0.55), radius: 40, y: 20)

            VStack(alignment: .leading, spacing: 28) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(.audiobookPlayerLabel)
                        .font(.siloSmall.weight(.semibold))
                        .textCase(.uppercase)
                        .kerning(2)
                        .foregroundStyle(.secondary)

                    AudioPlayerTitleBlock(
                        player: player,
                        alignment: .leading,
                        spacing: 10,
                        titleFont: .siloTitle,
                        subtitleFont: .siloBody,
                        chapterFont: .siloCaption
                    )
                }

                AudioScrubberSection(player: player)
                    .mediaLayoutDirection()

                HStack(spacing: 20) {
                    Button {
                        player.previousChapter()
                    } label: {
                        Image(systemName: "backward.end.fill")
                    }
                    .accessibilityLabel(Text(.audiobookTransportPreviousChapter))

                    Button {
                        player.skipBackward()
                    } label: {
                        Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    }
                    .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward))

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .frame(minWidth: 80)
                    }
                    .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

                    Button {
                        player.skipForward()
                    } label: {
                        Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: player.skipIntervals.forward))
                    }
                    .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))

                    Button {
                        player.nextChapter()
                    } label: {
                        Image(systemName: "forward.end.fill")
                    }
                    .accessibilityLabel(Text(.audiobookTransportNextChapter))
                }
                .buttonStyle(.bordered)
                .mediaLayoutDirection()

                HStack(spacing: 20) {
                    Menu {
                        AudioSpeedMenuContent(player: player, locale: locale)
                    } label: {
                        Label {
                            Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale))
                        } icon: {
                            Image(systemName: "speedometer")
                        }
                    }
                    .accessibilityLabel(Text(.audiobookSpeedTitle))

                    Menu {
                        AudioSleepMenuContent(player: player)
                    } label: {
                        Label {
                            if player.sleepTimer.isActive {
                                Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            } else {
                                Text(.audiobookSleepTimerButton)
                            }
                        } icon: {
                            Image(systemName: player.sleepTimer.isActive ? "moon.fill" : "moon")
                        }
                        .monospacedDigit()
                    }
                    .accessibilityLabel(Text(.audiobookSleepTimerTitle))

                    if !player.chapters.isEmpty {
                        Button(action: onShowChapters) {
                            Label(.audiobookChaptersOpen, systemImage: "list.bullet")
                        }
                    }

                    Button(action: onStop) {
                        Label(.audiobookPlayerStop, systemImage: "xmark")
                    }
                    .accessibilityLabel(Text(.audiobookPlayerStopListening))
                }
                .buttonStyle(.bordered)
                .font(.siloCaption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, SiloTheme.safePadding)
        .padding(.vertical, 60)
    }
}
#endif
