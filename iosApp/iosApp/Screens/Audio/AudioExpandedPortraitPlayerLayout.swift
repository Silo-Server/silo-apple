#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Open Duo Portrait & iPad Portrait (Option B: Big-Art Stage + Floating Glass Dock)

/// Full-window portrait player for Open iPhone Duo (`669 x 951`) and iPad
/// Portrait (`834-1032 x 1194-1376`): commanding breathing cover over drifting
/// mesh, wide scrubber and 5-button transport, and a floating Liquid Glass
/// capsule dock that expands inline into Chapters, Sleep, or Speed while
/// keeping a compact Now Playing header active.
struct ExpandedPortraitAudioPlayerLayout: View {
    typealias InspectorTab = AudioFullPlayerLayout.InspectorTab

    let player: AudioPlayerViewModel
    var isPreparing = false
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @State private var openInspectorTab: InspectorTab?

    init(
        player: AudioPlayerViewModel,
        isPreparing: Bool = false,
        initialInspectorTab: InspectorTab? = nil,
        onMinimize: @escaping () -> Void,
        onStop: @escaping () -> Void
    ) {
        self.player = player
        self.isPreparing = isPreparing
        _openInspectorTab = State(initialValue: initialInspectorTab)
        self.onMinimize = onMinimize
        self.onStop = onStop
    }

    private var hasChapters: Bool { !player.chapters.isEmpty }

    private func coverSide(for size: CGSize) -> CGFloat {
        let byWidth = size.width * 0.48
        let byHeight = size.height * 0.35
        return min(max(min(byWidth, byHeight), 240), 372)
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                if let activeTab = openInspectorTab {
                    drawerHeader
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                        .padding(.bottom, 16)

                    AudioInspectorSurface(
                        player: player,
                        selectedTab: Binding(
                            get: {
                                AudioFullPlayerLayout.resolvedInspectorTab(activeTab, hasChapters: hasChapters)
                            },
                            set: { newTab in
                                openInspectorTab = newTab
                            }
                        )
                    )
                    .frame(maxWidth: 640, maxHeight: .infinity)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    stageView(coverSide: coverSide(for: proxy.size))
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: openInspectorTab == nil)
        .onChange(of: hasChapters) { _, currentHasChapters in
            if let openInspectorTab {
                let resolved = AudioFullPlayerLayout.resolvedInspectorTab(
                    openInspectorTab,
                    hasChapters: currentHasChapters
                )
                if resolved != openInspectorTab {
                    self.openInspectorTab = resolved
                }
            }
        }
    }

    private func stageView(coverSide: CGFloat) -> some View {
        VStack(spacing: 0) {
            stageTopBar
                .padding(.horizontal, 24)
                .padding(.top, 12)

            Spacer(minLength: 18)

            AudioPlayerCover(player: player, cornerRadius: 24, shadowRadius: 34)
                .frame(width: coverSide, height: coverSide)

            Spacer(minLength: 24)

            AudioPlayerTitleBlock(
                player: player,
                alignment: .center,
                spacing: 7,
                titleFont: .title2.weight(.bold),
                subtitleFont: .body,
                chapterFont: .subheadline.weight(.medium)
            )
            .frame(maxWidth: 540)
            .padding(.horizontal, 24)

            Spacer(minLength: 22)

            VStack(spacing: 24) {
                AudioScrubberSection(player: player)
                    .mediaLayoutDirection()
                    .frame(maxWidth: 540)

                AudioTransportControls(player: player, compact: false)
                    .mediaLayoutDirection()
            }
            .padding(.horizontal, 28)
            .audioPlayerPreparing(isPreparing)

            Spacer(minLength: 22)

            floatingCapsuleDock
                .opacity(isPreparing ? 0 : 1)
                .allowsHitTesting(!isPreparing)
                .padding(.bottom, 22)
        }
    }

    private var stageTopBar: some View {
        HStack {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            Spacer()

            if player.sleepTimer.isActive {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                        openInspectorTab = .sleep
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "moon.fill")
                            .font(.caption.weight(.semibold))
                        Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(player.palette.accent)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .siloGlass(in: Capsule())
                }
                .accessibilityLabel(Text(.audiobookSleepTimerTitle))
            }

            Spacer()

            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
    }

    private var floatingCapsuleDock: some View {
        HStack(spacing: 6) {
            dockButton(
                title: Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale)),
                systemImage: "speedometer",
                isActive: player.playbackRate != 1.0,
                accessibilityLabel: Text(.audiobookSpeedTitle)
            ) {
                openInspector(.speed)
            }

            dockButton(
                title: player.sleepTimer.isActive
                    ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                    : Text(.audiobookSleepTimerButton),
                systemImage: player.sleepTimer.isActive ? "moon.fill" : "moon",
                isActive: player.sleepTimer.isActive,
                accessibilityLabel: Text(.audiobookSleepTimerTitle)
            ) {
                openInspector(.sleep)
            }

            if hasChapters {
                dockButton(
                    title: Text(.optionsChapters),
                    systemImage: "list.bullet",
                    isActive: false,
                    accessibilityLabel: Text(.audiobookChaptersOpen)
                ) {
                    openInspector(.chapters)
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1, height: 22)
                .padding(.horizontal, 4)

            AudioAirPlayButton(accent: player.palette.accent, size: 38, showsBackground: false)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .siloGlass(in: Capsule(), tint: .black.opacity(0.24))
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    private func dockButton(
        title: Text,
        systemImage: String,
        isActive: Bool,
        accessibilityLabel: Text,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                title
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? player.palette.accent : Color.siloOnSurface)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background {
                if isActive {
                    Capsule().fill(player.palette.accent.opacity(0.16))
                }
            }
            .contentShape(Capsule())
        }
        .accessibilityLabel(accessibilityLabel)
    }

    private var drawerHeader: some View {
        HStack(spacing: 14) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                    openInspectorTab = nil
                }
            } label: {
                HStack(spacing: 12) {
                    AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 10)
                        .frame(width: 48, height: 48)
                        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(player.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(1)

                        AudioChapterSubtitleLine(
                            player: player,
                            alignment: .leading,
                            font: .caption.weight(.medium)
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle().fill(player.palette.accent)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color.black.opacity(0.85))
                }
                .frame(width: 42, height: 42)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                    openInspectorTab = nil
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 42, height: 42)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.commonDone))
        }
        .frame(maxWidth: 640)
    }

    private func openInspector(_ tab: InspectorTab) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
            openInspectorTab = AudioFullPlayerLayout.resolvedInspectorTab(tab, hasChapters: hasChapters)
        }
    }
}
#endif
