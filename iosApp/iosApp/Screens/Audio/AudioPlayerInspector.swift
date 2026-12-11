#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Shared Concentric Glass Inspector (Chapters / Sleep / Speed)

/// Reusable Concentric Liquid Glass inspector shared by Open Duo/iPad Landscape
/// and Open Duo/iPad Portrait inline drawers.
struct AudioInspectorSurface: View {
    typealias InspectorTab = AudioFullPlayerLayout.InspectorTab

    let player: AudioPlayerViewModel
    @Binding var selectedTab: InspectorTab
    var onClose: (() -> Void)? = nil

    @Environment(\.locale) private var locale

    private var hasChapters: Bool { !player.chapters.isEmpty }
    private var availableTabs: [InspectorTab] {
        AudioFullPlayerLayout.availableInspectorTabs(hasChapters: hasChapters)
    }
    private var activeTab: InspectorTab {
        AudioFullPlayerLayout.resolvedInspectorTab(selectedTab, hasChapters: hasChapters)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                segmentedBar

                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.siloSecondaryText)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.08), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(.commonDone))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()
                .overlay(Color.white.opacity(0.08))

            Group {
                switch activeTab {
                case .chapters:
                    AudioInspectorChaptersList(player: player)
                case .sleep:
                    AudioInspectorSleepPanel(player: player)
                case .speed:
                    AudioInspectorSpeedPanel(player: player)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
                .overlay(Color.white.opacity(0.08))

            inspectorFooter
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .modifier(AudioConcentricGlassSurface(tintOpacity: 0.24))
        .onChange(of: hasChapters, initial: true) {
            if selectedTab != activeTab { selectedTab = activeTab }
        }
    }

    private var segmentedBar: some View {
        HStack(spacing: 4) {
            ForEach(availableTabs, id: \.self) { tab in
                let isSelected = activeTab == tab
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tabIcon(tab))
                            .font(.caption.weight(.semibold))
                        tabTitle(tab)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? Color.siloOnSurface : Color.siloSecondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if isSelected {
                            Capsule().fill(Color.white.opacity(0.16))
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.white.opacity(0.06), in: Capsule())
    }

    private func tabIcon(_ tab: InspectorTab) -> String {
        switch tab {
        case .chapters: "list.bullet"
        case .sleep: player.sleepTimer.isActive ? "moon.fill" : "moon"
        case .speed: "speedometer"
        }
    }

    private func tabTitle(_ tab: InspectorTab) -> Text {
        switch tab {
        case .chapters: Text(.optionsChapters)
        case .sleep: Text(.audiobookSleepTimerButton)
        case .speed: Text(.playerSettingsSpeed)
        }
    }

    private var inspectorFooter: some View {
        HStack(spacing: 12) {
            let remaining = AudioFullPlayerView.compactDurationLabel(
                player.effectiveBookRemainingSeconds,
                locale: locale
            )
            if !remaining.isEmpty {
                Text(.detailAudiobookLeftInBook(remaining))
                    .font(.footnote.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            AudioAirPlayButton(accent: player.palette.accent, size: 36)
        }
    }
}

/// Live chapters list with completed checkmarks, chapter durations, timestamps,
/// and active waveform highlight. Shared by landscape inspector, portrait
/// inline drawer, and tabletop lower deck.
struct AudioInspectorChaptersList: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        let chapters = player.chapters
        let currentID = player.currentChapter?.id
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 4) {
                    ForEach(chapters.indices, id: \.self) { offset in
                        let chapter = chapters[offset]
                        let entry = AudioChapterEntry.entry(for: chapter, at: offset, in: player, locale: locale)
                        AudioChapterRow(entry: entry, accent: player.palette.accent, isCompact: true) {
                            player.jumpToChapter(chapter)
                        }
                        .id(chapter.id)
                    }
                }
                .padding(12)
            }
            .onAppear {
                if let currentID {
                    proxy.scrollTo(currentID, anchor: .center)
                }
            }
            .onChange(of: currentID) { oldID, newID in
                if let newID {
                    if oldID == nil {
                        proxy.scrollTo(newID, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
    }
}

/// Live Sleep Timer panel with active preset highlighting and End-of-Chapter
/// sleep support. Shared by landscape inspector, portrait drawer, and tabletop
/// lower deck.
struct AudioInspectorSleepPanel: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 16) {
                Image(systemName: player.sleepTimer.isActive ? "moon.fill" : "moon")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(player.sleepTimer.isActive ? player.palette.accent : Color.siloSecondaryText)

                if player.sleepTimer.isActive {
                    VStack(spacing: 4) {
                        Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(player.palette.accent)

                        if player.sleepTimer.isEndOfChapter {
                            Label(.playerHudChapter, systemImage: "forward.end")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(player.palette.accent.opacity(0.88))
                        }
                    }
                } else {
                    Text(.audiobookSleepTimerOff)
                        .font(.headline)
                        .foregroundStyle(Color.siloSecondaryText)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    sleepPresetButton(
                        title: Text(.audiobookSleepTimerOff),
                        isActive: !player.sleepTimer.isActive
                    ) {
                        player.cancelSleepTimer()
                    }
                    ForEach([15, 30, 60], id: \.self) { minutes in
                        sleepPresetButton(
                            title: Text(.audiobookSleepTimerMinutesShort(minutes)),
                            isActive: player.sleepTimer.activePresetMinutes == minutes
                        ) {
                            player.startSleepTimer(minutes: minutes)
                        }
                    }
                }
                .padding(.horizontal, 18)

                if player.canSleepEndOfChapter {
                    endOfChapterButton
                        .padding(.horizontal, 18)
                }
            }
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func sleepPresetButton(title: Text, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            title
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isActive ? Color.black : Color.siloOnSurface)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isActive ? player.palette.accent : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }

    private var endOfChapterButton: some View {
        let isActive = player.sleepTimer.isEndOfChapter
        let chapterLeftText = player.effectiveChapterRemainingSeconds
            .map { AudioFullPlayerView.compactDurationLabel($0, locale: locale) }
            .flatMap { $0.isEmpty ? nil : $0 }
        return Button {
            player.startSleepEndOfChapter()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "forward.end")
                    .font(.subheadline.weight(.semibold))
                Text(.playerHudChapter)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if let chapterLeftText {
                    Text(.detailAudiobookTimeLeft(chapterLeftText))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .opacity(isActive ? 0.85 : 0.72)
                }
            }
            .foregroundStyle(isActive ? Color.black : Color.siloOnSurface)
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isActive ? player.palette.accent : Color.white.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
    }
}

/// Playback speed selector showing live speed-adjusted remaining book time.
/// Shared by landscape inspector, portrait drawer, and tabletop lower deck.
struct AudioInspectorSpeedPanel: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        let remaining = AudioFullPlayerView.compactDurationLabel(
            player.effectiveBookRemainingSeconds,
            locale: locale
        )
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 16) {
                VStack(spacing: 4) {
                    Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale))
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(player.palette.accent)

                    if !remaining.isEmpty {
                        Text(.detailAudiobookLeftInBook(remaining))
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
                    ForEach(AudioPlayerViewModel.availableRates, id: \.self) { rate in
                        let isSelected = abs(player.playbackRate - rate) < 0.001
                        Button {
                            player.setPlaybackRate(rate)
                        } label: {
                            Text(verbatim: AudioFullPlayerView.rateLabel(rate, locale: locale))
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? Color.black : Color.siloOnSurface)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(isSelected ? player.palette.accent : Color.white.opacity(0.08))
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
            }
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
#endif
