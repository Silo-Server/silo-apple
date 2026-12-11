import SwiftUI

#if !os(tvOS)
// MARK: - iPhone / Folded Duo / Mac Portrait layout

struct PortraitPlayerLayout: View {
    let player: AudioPlayerViewModel
    /// True while the session loads. The controls keep their layout but stay
    /// hidden under a spinner, so nothing shifts when playback starts.
    var isPreparing = false
    #if os(iOS)
    /// Non-nil on the folded iPhone Duo (`466 x 678`): moves Minimize and Stop
    /// into a vertical glass pill inside the status column so the cover and
    /// transport reclaim full vertical breathing room.
    var statusColumn: StatusColumnLayout? = nil
    #endif
    let onShowChapters: () -> Void
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var isFoldedColumn: Bool {
        #if os(iOS)
        statusColumn != nil
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            if !isFoldedColumn {
                topBar
            }

            Spacer(minLength: isFoldedColumn ? 14 : 16)

            cover
                .frame(maxWidth: isFoldedColumn ? 232 : 420)
                .padding(.horizontal, isFoldedColumn ? 16 : 36)

            Spacer(minLength: isFoldedColumn ? 16 : 28)

            titleBlock

            Spacer(minLength: isFoldedColumn ? 14 : 24)

            controls

            Spacer(minLength: isFoldedColumn ? 14 : 20)
        }
        .padding(.horizontal, isFoldedColumn ? 16 : 24)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .overlay {
            if let statusColumn {
                foldedStatusColumnControls(statusColumn)
            }
        }
        #endif
    }

    #if os(iOS)
    /// Bottom-anchored inside the folded status column (matching
    /// `StatusColumnLayout.bottomMargin`) so Minimize and Stop never collide with
    /// the Now Playing Live Activity or system status indicators at the top.
    private func foldedStatusColumnControls(_ layout: StatusColumnLayout) -> some View {
        HStack(spacing: 0) {
            if layout.edge == .trailing { Spacer(minLength: 0) }
            VStack(spacing: 0) {
                Spacer(minLength: 0)

                VStack(spacing: AudioFullPlayerLayout.foldedControlsSpacing) {
                    Button(action: onMinimize) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.siloOnSurface)
                            .frame(
                                width: AudioFullPlayerLayout.foldedControlsButtonSize,
                                height: AudioFullPlayerLayout.foldedControlsButtonSize
                            )
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(.audiobookPlayerMinimize))

                    Button(action: onStop) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.siloOnSurface.opacity(0.85))
                            .frame(
                                width: AudioFullPlayerLayout.foldedControlsButtonSize,
                                height: AudioFullPlayerLayout.foldedControlsButtonSize
                            )
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(.audiobookPlayerStopListening))
                }
                .buttonStyle(.plain)
                .padding(.vertical, AudioFullPlayerLayout.foldedControlsVerticalPadding)
                .frame(width: StatusColumnLayout.pillWidth)
                .siloGlass(in: Capsule())
                .padding(.bottom, StatusColumnLayout.bottomMargin)
            }
            .statusColumnCentered(layout)
            .frame(maxHeight: .infinity)
            if layout.edge == .leading { Spacer(minLength: 0) }
        }
        .ignoresSafeArea(edges: [layout.edgeSet, .bottom])
    }
    #endif

    private var controls: some View {
        VStack(spacing: 0) {
            AudioScrubberSection(player: player)
                .mediaLayoutDirection()
                .padding(.horizontal, isFoldedColumn ? 4 : 8)

            AudioTransportControls(player: player, compact: isFoldedColumn)
                .mediaLayoutDirection()
                .padding(.top, isFoldedColumn ? 12 : 20)

            AudioOptionsRow(
                player: player,
                compact: isFoldedColumn,
                onShowChapters: onShowChapters
            )
            .padding(.top, isFoldedColumn ? 16 : 26)
        }
        .audioPlayerPreparing(isPreparing)
        .animation(.easeOut(duration: 0.2), value: isPreparing)
    }

    private var topBar: some View {
        HStack {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            Spacer()

            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.top, 8)
    }

    private var cover: some View {
        AudioPlayerCover(player: player, cornerRadius: 20, shadowRadius: 28, restingScale: 0.92)
    }

    private var titleBlock: some View {
        AudioPlayerTitleBlock(player: player, alignment: .center, spacing: 6, titleFont: .title3.weight(.bold))
            .padding(.horizontal, 8)
    }
}

/// Shared speed / sleep / chapters / AirPlay option chips used by portrait and
/// folded iPhone Duo audiobook player layouts.
struct AudioOptionsRow: View {
    let player: AudioPlayerViewModel
    var compact: Bool = false
    let onShowChapters: () -> Void

    @Environment(\.locale) private var locale

    private var chapterCompactLabel: String? {
        guard !player.chapters.isEmpty else { return nil }
        let total = LocaleFormat.integer(player.chapters.count, locale: locale)
        if let index = player.currentChapterIndex {
            return "\(LocaleFormat.integer(index + 1, locale: locale))/\(total)"
        }
        return total
    }

    var body: some View {
        HStack(spacing: compact ? 6 : 10) {
            Menu {
                AudioSpeedMenuContent(player: player, locale: locale)
            } label: {
                AudioOptionChip(
                    title: Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale)),
                    systemImage: "speedometer",
                    isActive: player.playbackRate != 1.0,
                    accent: player.palette.accent,
                    compact: compact
                )
            }
            .accessibilityLabel(Text(.audiobookSpeedTitle))
            .accessibilityValue(AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale))

            Menu {
                AudioSleepMenuContent(player: player)
            } label: {
                AudioOptionChip(
                    title: player.sleepTimer.isActive
                        ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                        : Text(.audiobookSleepTimerButton),
                    systemImage: player.sleepTimer.isActive ? "moon.fill" : "moon",
                    isActive: player.sleepTimer.isActive,
                    accent: player.palette.accent,
                    compact: compact
                )
            }
            .accessibilityLabel(Text(.audiobookSleepTimerTitle))
            .accessibilityValue(
                player.sleepTimer.isActive
                    ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                    : Text(.audiobookSleepTimerOff)
            )

            if !player.chapters.isEmpty {
                Button(action: onShowChapters) {
                    AudioOptionChip(
                        title: compact, chapterCompactLabel: chapterCompactLabel,
                        systemImage: "list.bullet",
                        isActive: false,
                        accent: player.palette.accent,
                        compact: compact
                    )
                }
                .accessibilityLabel(Text(.audiobookChaptersOpen))
            }

            #if os(iOS)
            AudioAirPlayButton(accent: player.palette.accent, size: compact ? 36 : 40)
            #endif
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
    }
}

/// Small translucent capsule used for the secondary controls row.
struct AudioOptionChip: View {
    let title: Text
    let systemImage: String
    let isActive: Bool
    let accent: Color
    var compact: Bool = false

    init(
        title: Text,
        systemImage: String,
        isActive: Bool,
        accent: Color,
        compact: Bool = false
    ) {
        self.title = title
        self.systemImage = systemImage
        self.isActive = isActive
        self.accent = accent
        self.compact = compact
    }

    init(
        title compactMode: Bool,
        chapterCompactLabel: String?,
        systemImage: String,
        isActive: Bool,
        accent: Color,
        compact: Bool
    ) {
        if compactMode, let chapterCompactLabel {
            self.title = Text(verbatim: chapterCompactLabel)
        } else {
            self.title = Text(.audiobookChaptersOpen)
        }
        self.systemImage = systemImage
        self.isActive = isActive
        self.accent = accent
        self.compact = compact
    }

    var body: some View {
        HStack(spacing: compact ? 5 : 6) {
            Image(systemName: systemImage)
                .font((compact ? Font.caption : Font.footnote).weight(.semibold))
            title
                .font((compact ? Font.caption : Font.footnote).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? accent : Color.siloOnSurface)
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 8 : 9)
        .background(.white.opacity(0.08), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                isActive ? accent.opacity(0.5) : Color.siloOutline,
                lineWidth: 1
            )
        }
        .contentShape(Capsule())
    }
}
#endif
