#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Tabletop / Laptop half-folded layout (Option A: Zero-Tip Stage Top + Mode-Switching Lower Deck)

/// Tabletop audiobook posture for half-folded iPhone Duo (`669 x 951pt`):
/// upper angled screen is 100% hands-free (zero interactive controls to avoid
/// tipping the phone), displaying breathing cover, sleep badge, title, author,
/// current chapter, and live chapter progress; lower flat touch deck holds
/// Minimize, Stop, and an inline switcher across Playback, Chapters, Sleep, and
/// Speed so no modal sheet ever crosses the physical hinge.
struct TabletopAudioPlayerLayout: View {
    typealias DeckTab = AudioFullPlayerLayout.TabletopDeckTab

    let player: AudioPlayerViewModel
    let tabletop: PlayerTabletopLayout
    var isPreparing = false
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @State private var selectedDeckTab: DeckTab

    init(
        player: AudioPlayerViewModel,
        tabletop: PlayerTabletopLayout,
        isPreparing: Bool = false,
        initialDeckTab: DeckTab = .playback,
        onMinimize: @escaping () -> Void,
        onStop: @escaping () -> Void
    ) {
        self.player = player
        self.tabletop = tabletop
        self.isPreparing = isPreparing
        _selectedDeckTab = State(initialValue: initialDeckTab)
        self.onMinimize = onMinimize
        self.onStop = onStop
    }

    private var hasChapters: Bool { !player.chapters.isEmpty }
    private var availableTabs: [DeckTab] {
        AudioFullPlayerLayout.availableTabletopDeckTabs(hasChapters: hasChapters)
    }
    private var activeTab: DeckTab {
        AudioFullPlayerLayout.resolvedTabletopDeckTab(selectedDeckTab, hasChapters: hasChapters)
    }

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let upperHeight = max(0, tabletop.videoMaxY - frame.minY)
            let creaseGap = max(0, tabletop.controlsMinY - tabletop.videoMaxY)
            let lowerContentMinHeight = max(0, proxy.size.height - upperHeight - creaseGap - 74)

            VStack(spacing: 0) {
                upperStage(height: upperHeight)
                    .frame(maxWidth: .infinity)
                    .frame(height: upperHeight)

                Spacer()
                    .frame(height: creaseGap)

                lowerDeck(contentMinHeight: lowerContentMinHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
        }
        .onChange(of: hasChapters) { _, currentHasChapters in
            let resolved = AudioFullPlayerLayout.resolvedTabletopDeckTab(
                selectedDeckTab,
                hasChapters: currentHasChapters
            )
            if selectedDeckTab != resolved {
                selectedDeckTab = resolved
            }
        }
    }

    /// 100% hands-free angled display: no tappable buttons above the crease.
    private func upperStage(height: CGFloat) -> some View {
        let coverSide = min(max(height * 0.62, 132), 236)
        return HStack(spacing: 28) {
            AudioPlayerCover(player: player, cornerRadius: 20, shadowRadius: 28, shadowOpacity: 0.6)
                .frame(width: coverSide, height: coverSide)

            VStack(alignment: .leading, spacing: 8) {
                if player.sleepTimer.isActive {
                    HStack(spacing: 6) {
                        Image(systemName: "moon.fill")
                            .font(.caption.weight(.semibold))
                        Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(player.palette.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(player.palette.accent.opacity(0.16), in: Capsule())
                }

                Text(player.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(2)

                if let subtitle = player.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let chapter = player.currentChapter {
                    Text(chapter.displayTitle(locale: locale))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(player.palette.accent)
                        .lineLimit(2)
                        .padding(.top, 2)
                }

                if let progress = player.currentChapterProgress {
                    TabletopChapterProgressMeter(
                        progress: progress,
                        accent: player.palette.accent,
                        chapterRemaining: player.effectiveChapterRemainingSeconds,
                        bookRemaining: player.effectiveBookRemainingSeconds
                    )
                    .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
    }

    private func lowerDeck(contentMinHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            deckTopBar
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)

            Divider()
                .overlay(Color.white.opacity(0.08))

            Group {
                switch activeTab {
                case .playback:
                    ScrollView(.vertical, showsIndicators: false) {
                        playbackDeckBody
                            .frame(minHeight: contentMinHeight)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                case .chapters:
                    AudioInspectorChaptersList(player: player)
                case .sleep:
                    AudioInspectorSleepPanel(player: player)
                case .speed:
                    AudioInspectorSpeedPanel(player: player)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .audioPlayerPreparing(isPreparing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(AudioConcentricGlassSurface(tintOpacity: 0.28))
    }

    private var deckTopBar: some View {
        HStack(spacing: 10) {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            HStack(spacing: 4) {
                ForEach(availableTabs, id: \.self) { tab in
                    let isSelected = activeTab == tab
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            selectedDeckTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: deckTabIcon(tab))
                                .font(.caption.weight(.semibold))
                            deckTabTitle(tab)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(deckTabForeground(tab, isSelected: isSelected))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background {
                            if isSelected {
                                Capsule().fill(Color.white.opacity(0.16))
                            }
                        }
                        .contentShape(Capsule())
                    }
                }
            }
            .padding(3)
            .background(Color.white.opacity(0.06), in: Capsule())

            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .buttonStyle(.plain)
    }

    private func deckTabIcon(_ tab: DeckTab) -> String {
        switch tab {
        case .playback: "play.fill"
        case .chapters: "list.bullet"
        case .sleep: player.sleepTimer.isActive ? "moon.fill" : "moon"
        case .speed: "speedometer"
        }
    }

    private func deckTabTitle(_ tab: DeckTab) -> Text {
        switch tab {
        case .playback: Text(.playerHudPlayback)
        case .chapters: Text(.optionsChapters)
        case .sleep: Text(.audiobookSleepTimerButton)
        case .speed: Text(.playerSettingsSpeed)
        }
    }

    private func deckTabForeground(_ tab: DeckTab, isSelected: Bool) -> Color {
        if isSelected { return Color.siloOnSurface }
        switch tab {
        case .sleep where player.sleepTimer.isActive:
            return player.palette.accent
        case .speed where player.playbackRate != 1.0:
            return player.palette.accent
        default:
            return Color.siloSecondaryText
        }
    }

    private var playbackDeckBody: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 6)

            AudioScrubberSection(player: player)
                .mediaLayoutDirection()
                .padding(.horizontal, 24)

            AudioTransportControls(player: player, compact: false)
                .mediaLayoutDirection()

            HStack(spacing: 10) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        selectedDeckTab = .speed
                    }
                } label: {
                    AudioOptionChip(
                        title: Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale)),
                        systemImage: "speedometer",
                        isActive: player.playbackRate != 1.0,
                        accent: player.palette.accent,
                        compact: true
                    )
                }
                .accessibilityLabel(Text(.audiobookSpeedTitle))

                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        selectedDeckTab = .sleep
                    }
                } label: {
                    AudioOptionChip(
                        title: player.sleepTimer.isActive
                            ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            : Text(.audiobookSleepTimerButton),
                        systemImage: player.sleepTimer.isActive ? "moon.fill" : "moon",
                        isActive: player.sleepTimer.isActive,
                        accent: player.palette.accent,
                        compact: true
                    )
                }
                .accessibilityLabel(Text(.audiobookSleepTimerTitle))

                AudioAirPlayButton(accent: player.palette.accent, size: 36)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 10)
        }
        .padding(.vertical, 8)
    }
}

/// Read-only chapter progress bar for the hands-free angled upper screen in
/// Tabletop / Laptop Mode.
struct TabletopChapterProgressMeter: View {
    let progress: Double
    let accent: Color
    let chapterRemaining: Double?
    let bookRemaining: Double

    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.14))
                    Capsule()
                        .fill(accent)
                        .frame(width: max(6, geo.size.width * min(max(progress, 0), 1)))
                }
            }
            .frame(height: 5)
            .mediaLayoutDirection()

            HStack(spacing: 10) {
                if let chapterRemaining {
                    let formatted = AudioFullPlayerView.compactDurationLabel(chapterRemaining, locale: locale)
                    if !formatted.isEmpty {
                        Text(.detailAudiobookTimeLeft(formatted))
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(accent.opacity(0.9))
                    }
                }

                Spacer(minLength: 4)

                let bookText = AudioFullPlayerView.compactDurationLabel(bookRemaining, locale: locale)
                if !bookText.isEmpty {
                    Text(.detailAudiobookLeftInBook(bookText))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
#endif
