import SwiftUI

// Pieces every audiobook player layout shares: the cover, the title block,
// the starting spinner, and the speed, sleep and chapter lines.

#if os(iOS)
/// The floating controls on the expanded, split and tent layouts.
struct AudioGlassButton: View {
    let symbol: String
    let label: LocalizedStringResource
    var size: CGFloat = 44
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: size, height: size)
                .siloGlass(in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(Text(label))
    }
}
#endif

/// The book cover, settling back a little while paused.
struct AudioPlayerCover: View {
    let player: AudioPlayerViewModel
    let cornerRadius: CGFloat
    let shadowRadius: CGFloat
    var shadowOpacity: Double = 0.55
    /// The cover's scale while paused.
    var restingScale: CGFloat = 0.93

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        AudioCoverArtView(urlString: player.posterUrl, cornerRadius: cornerRadius)
            .shadow(color: .black.opacity(shadowOpacity), radius: shadowRadius, y: shadowRadius / 2)
            .scaleEffect(reduceMotion || player.isPlaying ? 1 : restingScale)
            .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)
    }
}

/// The title, author line and current chapter.
struct AudioPlayerTitleBlock: View {
    let player: AudioPlayerViewModel
    let alignment: HorizontalAlignment
    let spacing: CGFloat
    let titleFont: Font
    var subtitleFont: Font = .subheadline
    var chapterFont: Font = .footnote.weight(.medium)

    var body: some View {
        VStack(alignment: alignment, spacing: spacing) {
            Text(player.title)
                .font(titleFont)
                .multilineTextAlignment(textAlignment)
                .lineLimit(2)

            if let subtitle = player.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(subtitleFont)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(textAlignment)
                    .lineLimit(1)
            }

            AudioChapterSubtitleLine(player: player, alignment: textAlignment, font: chapterFont)
                .padding(.top, 2)
        }
    }

    private var textAlignment: TextAlignment {
        switch alignment {
        case .leading: .leading
        case .trailing: .trailing
        default: .center
        }
    }
}

extension View {
    /// While the session loads, the controls keep their layout but stay
    /// hidden under a spinner, so nothing shifts when playback starts.
    func audioPlayerPreparing(_ isPreparing: Bool) -> some View {
        opacity(isPreparing ? 0 : 1)
            .allowsHitTesting(!isPreparing)
            .accessibilityHidden(isPreparing)
            .overlay {
                if isPreparing {
                    ProgressView()
                        .controlSize(.large)
                        .accessibilityLabel(Text(.audiobookPlayerStarting))
                }
            }
    }
}

/// Shared Sleep Timer menu options (Off, 15m, 30m, 60m, and End of Chapter).
struct AudioSleepMenuContent: View {
    let player: AudioPlayerViewModel

    var body: some View {
        Button {
            player.cancelSleepTimer()
        } label: {
            if !player.sleepTimer.isActive {
                Label(.audiobookSleepTimerOff, systemImage: "checkmark")
            } else {
                Text(.audiobookSleepTimerOff)
            }
        }

        ForEach([15, 30, 60], id: \.self) { minutes in
            Button {
                player.startSleepTimer(minutes: minutes)
            } label: {
                if player.sleepTimer.activePresetMinutes == minutes {
                    Label(.audiobookSleepTimerMinutesShort(minutes), systemImage: "checkmark")
                } else {
                    Text(.audiobookSleepTimerMinutesShort(minutes))
                }
            }
        }

        if player.canSleepEndOfChapter {
            Button {
                player.startSleepEndOfChapter()
            } label: {
                Label(
                    .playerHudChapter,
                    systemImage: player.sleepTimer.isEndOfChapter ? "checkmark" : "forward.end"
                )
            }
        }
    }
}

/// Shared speed menu items with active checkmark.
struct AudioSpeedMenuContent: View {
    let player: AudioPlayerViewModel
    let locale: Locale

    var body: some View {
        ForEach(AudioPlayerViewModel.availableRates, id: \.self) { rate in
            let isSelected = abs(player.playbackRate - rate) < 0.001
            Button {
                player.setPlaybackRate(rate)
            } label: {
                if isSelected {
                    Label {
                        Text(verbatim: AudioFullPlayerView.rateLabel(rate, locale: locale))
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                } else {
                    Text(verbatim: AudioFullPlayerView.rateLabel(rate, locale: locale))
                }
            }
        }
    }
}

/// Renders the current chapter title alongside its speed-adjusted remaining
/// time when available.
struct AudioChapterSubtitleLine: View {
    let player: AudioPlayerViewModel
    var alignment: TextAlignment = .center
    var lineLimit: Int = 1
    var font: Font = .footnote.weight(.medium)

    @Environment(\.locale) private var locale

    var body: some View {
        if let chapter = player.currentChapter {
            let title = chapter.displayTitle(locale: locale)
            let leftText = remainingLabel
            let combined = leftText.map { "\(title) · \($0)" } ?? title
            Text(verbatim: combined)
                .font(font)
                .monospacedDigit()
                .foregroundStyle(player.palette.accent.opacity(0.95))
                .multilineTextAlignment(alignment)
                .lineLimit(lineLimit)
        }
    }

    private var remainingLabel: String? {
        guard let seconds = player.effectiveChapterRemainingSeconds else { return nil }
        let formatted = AudioFullPlayerView.compactDurationLabel(seconds, locale: locale)
        guard !formatted.isEmpty else { return nil }
        return AppLanguage.string(.detailAudiobookTimeLeft(formatted), locale: locale)
    }
}
