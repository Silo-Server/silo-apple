import SwiftUI

/// Pure adaptive layout rule for `AudioMiniPlayerView`.
enum AudioMiniPlayerLayout {
    /// Regular-width non-inline shelves (Open iPhone Duo, iPad, Mac) have room
    /// for skip-back, active sleep timer badge, and chapter remaining time;
    /// Closed Duo, iPhone, and minimized inline pills stay single-action.
    static func showsExpandedControls(isRegularWidth: Bool, isInline: Bool) -> Bool {
        isRegularWidth && !isInline
    }
}

/// Persistent bottom mini player shown while an audiobook session is
/// active. Tapping the metadata reopens the full player; the accent
/// progress hairline along the bottom edge tracks book position.
struct AudioMiniPlayerView: View {
    @Environment(AudioPlaybackStore.self) private var audioStore
    var style: NowPlayingBarStyle = .card
    @Environment(\.nowPlayingAccessoryIsInline) private var isInline
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var showsExpandedControls: Bool {
        #if os(iOS)
        let isRegular = horizontalSizeClass == .regular
        #else
        let isRegular = true
        #endif
        return AudioMiniPlayerLayout.showsExpandedControls(
            isRegularWidth: isRegular,
            isInline: isInline
        )
    }

    /// `.inline` is the minimized-tab-bar slot — collapse to a single line so the
    /// bar fits the compact pill without truncating.
    var body: some View {
        let player = audioStore.player
        if player.hasActiveSession {
            HStack(spacing: showsExpandedControls ? 12 : 10) {
                Button {
                    audioStore.showFullPlayer()
                } label: {
                    HStack(spacing: 12) {
                        AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 8)
                            .frame(width: isInline ? 34 : 46, height: isInline ? 34 : 46)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(player.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if !isInline {
                                AudioMiniSubtitleLine(
                                    player: player,
                                    showsRemainingTime: showsExpandedControls
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.audiobookMiniPlayerNowPlaying(player.title)))
                .accessibilityHint(Text(.audiobookMiniPlayerOpenHint))

                if showsExpandedControls, player.sleepTimer.isActive {
                    AudioMiniSleepBadge(player: player)
                }

                HStack(spacing: 2) {
                    if showsExpandedControls {
                        Button {
                            player.skipBackward()
                        } label: {
                            Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                                .font(.body.weight(.semibold))
                                .frame(width: 40, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward)
                        )
                    }

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.body.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))
                }
                .mediaLayoutDirection()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, isInline ? 4 : 8)
            .modifier(NowPlayingBarChrome(style: style))
            .overlay(alignment: .bottom) {
                AudioMiniProgressLine(player: player)
                    // Inset so the hairline stays inside the card's rounded corners.
                    .padding(.horizontal, 12)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, style == .card ? 16 : 0)
            .padding(.bottom, style == .card ? 8 : 0)
        }
    }
}

/// Subtitle row for the mini player. Kept as a child view so reading
/// speed-adjusted remaining time on regular widths isolates clock-tick updates
/// from the cover art and transport buttons.
private struct AudioMiniSubtitleLine: View {
    let player: AudioPlayerViewModel
    let showsRemainingTime: Bool

    @Environment(\.locale) private var locale

    var body: some View {
        Text(verbatim: subtitleText)
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var subtitleText: String {
        AudioMiniPlayerLayout.subtitleText(
            chapterTitle: player.currentChapter?.displayTitle(locale: locale),
            authorSubtitle: player.subtitle,
            currentTime: player.currentTime,
            remainingSeconds: player.effectiveChapterRemainingSeconds ?? player.effectiveBookRemainingSeconds,
            showsRemainingTime: showsRemainingTime,
            locale: locale
        )
    }
}

extension AudioMiniPlayerLayout {
    static func subtitleText(
        chapterTitle: String?,
        authorSubtitle: String?,
        currentTime: Double,
        remainingSeconds: Double,
        showsRemainingTime: Bool,
        locale: Locale
    ) -> String {
        let base: String
        if let chapterTitle, !chapterTitle.isEmpty {
            base = chapterTitle
        } else if let authorSubtitle, !authorSubtitle.isEmpty {
            base = authorSubtitle
        } else {
            base = PlayerTimeFormatter.formatHMS(currentTime, locale: locale)
        }

        guard showsRemainingTime else { return base }
        let formatted = AudioFullPlayerView.compactDurationLabel(remainingSeconds, locale: locale)
        guard !formatted.isEmpty else { return base }
        let left = AppLanguage.string(.detailAudiobookTimeLeft(formatted), locale: locale)
        return "\(base) · \(left)"
    }
}

/// Compact sleep timer countdown badge shown on regular-width mini bars while
/// a sleep timer is running.
private struct AudioMiniSleepBadge: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "moon.fill")
                .font(.caption2.weight(.semibold))
            Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        .foregroundStyle(player.palette.accent)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(player.palette.accent.opacity(0.14), in: Capsule())
        .accessibilityLabel(Text(.audiobookSleepTimerTitle))
        .accessibilityValue(
            Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
        )
    }
}

/// Accent progress hairline. A separate view so only it, not the whole bar,
/// re-renders on each playhead tick.
private struct AudioMiniProgressLine: View {
    let player: AudioPlayerViewModel

    private var fraction: CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(max(player.currentTime / player.duration, 0), 1))
    }

    var body: some View {
        Capsule()
            .fill(player.palette.accent)
            .frame(height: 2)
            .scaleEffect(x: fraction, y: 1, anchor: .leading)
            .allowsHitTesting(false)
            .mediaLayoutDirection()
    }
}
