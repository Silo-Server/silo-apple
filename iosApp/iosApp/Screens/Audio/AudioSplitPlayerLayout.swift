#if os(iOS)
import SwiftUI
import UIKit

// MARK: - Open Duo Landscape (Flat & Book) & iPad Landscape (Option C / iPad Option B)

/// Cinema Cover Mode + Toggleable Concentric Glass Inspector for Open iPhone Duo
/// landscape (`951 x 669`, flat or Book vertical fold) and iPad landscape
/// (`1024-1376 x 768-1032`). Defaults to immersive full-bleed Cinema Cover Mode;
/// tapping Chapters, Sleep, or Speed opens a capped-width Concentric Glass
/// inspector while keeping every pane clear of a physical vertical fold.
struct SplitAudioPlayerLayout: View {
    typealias InspectorTab = AudioFullPlayerLayout.InspectorTab

    let player: AudioPlayerViewModel
    let activeVerticalFold: ActiveFoldDivision?
    var isPreparing = false
    /// False on unfolded iPhone Duo landscape when Minimize, Chapters, Sleep,
    /// Speed, and Stop live in iOS 27.1+'s native vertical side toolbar.
    var showsTopBar = true
    @Binding var openInspectorTab: InspectorTab?
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    init(
        player: AudioPlayerViewModel,
        activeVerticalFold: ActiveFoldDivision?,
        isPreparing: Bool = false,
        showsTopBar: Bool = true,
        openInspectorTab: Binding<InspectorTab?>,
        onMinimize: @escaping () -> Void,
        onStop: @escaping () -> Void
    ) {
        self.player = player
        self.activeVerticalFold = activeVerticalFold
        self.isPreparing = isPreparing
        self.showsTopBar = showsTopBar
        _openInspectorTab = openInspectorTab
        self.onMinimize = onMinimize
        self.onStop = onStop
    }

    private var hasChapters: Bool { !player.chapters.isEmpty }
    private var showsInspector: Bool { openInspectorTab != nil }

    var body: some View {
        GeometryReader { proxy in
            let localSize = proxy.size
            let localFold = activeVerticalFold ?? ActiveFoldDivision.from(proxy)
            let metrics = AudioBookSplitGeometry.resolve(
                containerSize: localSize,
                activeVerticalFold: localFold,
                showsInspector: showsInspector
            )
            let stageHeight = max(0, localSize.height - 32 - (showsTopBar ? 58 : 0))
            VStack(spacing: showsTopBar ? 14 : 0) {
                if showsTopBar {
                    topBar
                }

                Group {
                    if let activeTab = openInspectorTab {
                        inspectorSplitStage(activeTab: activeTab, metrics: metrics, stageHeight: stageHeight)
                    } else {
                        cinemaCoverStage(
                            metrics: metrics,
                            stageHeight: stageHeight,
                            isBookFold: localFold?.orientation == .vertical,
                            isLargeCanvas: localSize.width >= 1080
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, AudioBookSplitGeometry.horizontalMargin)
            .padding(.vertical, 16)
            .frame(width: localSize.width, height: localSize.height)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: openInspectorTab)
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

    private var topBar: some View {
        HStack(spacing: 10) {
            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                        if openInspectorTab == nil {
                            openInspectorTab = AudioFullPlayerLayout.resolvedInspectorTab(
                                .chapters,
                                hasChapters: hasChapters
                            )
                        } else {
                            openInspectorTab = nil
                        }
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(openInspectorTab != nil ? player.palette.accent : Color.siloOnSurface)
                        .frame(width: 44, height: 44)
                        .siloGlass(in: Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .accessibilityLabel(Text(.optionsChapters))

                Button(action: onStop) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .siloGlass(in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel(Text(.audiobookPlayerStopListening))
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
    }

    private func cinemaCoverStage(
        metrics: AudioBookSplitGeometry,
        stageHeight: CGFloat,
        isBookFold: Bool,
        isLargeCanvas: Bool
    ) -> some View {
        return HStack(spacing: metrics.gapWidth) {
            VStack {
                Spacer(minLength: 0)
                AudioPlayerCover(player: player, cornerRadius: 24, shadowRadius: 36, shadowOpacity: 0.6)
                    .frame(width: metrics.cinemaCoverSide, height: metrics.cinemaCoverSide)
                Spacer(minLength: 0)
            }
            .frame(width: metrics.leadingWidth)

            ScrollView(.vertical, showsIndicators: false) {
                cinemaMetadataAndControls(metrics: metrics, isLargeCanvas: isLargeCanvas)
                    .frame(minHeight: stageHeight)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: metrics.trailingWidth)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isBookFold ? .leading : .center)
    }

    private func cinemaMetadataAndControls(metrics: AudioBookSplitGeometry, isLargeCanvas: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer(minLength: 8)

            VStack(alignment: .leading, spacing: isLargeCanvas ? 28 : 22) {
                AudioPlayerTitleBlock(
                    player: player,
                    alignment: .leading,
                    spacing: 8,
                    titleFont: (isLargeCanvas ? Font.title : Font.title2).weight(.bold),
                    subtitleFont: .body,
                    chapterFont: .subheadline.weight(.semibold)
                )

                VStack(spacing: 22) {
                    AudioScrubberSection(player: player)
                        .mediaLayoutDirection()

                    AudioTransportControls(
                        player: player,
                        density: AudioTransportControls.density(
                            forPaneWidth: metrics.trailingWidth,
                            preferCompactBelow: AudioTransportControls.regularMinimumWidth
                        )
                    )
                        .mediaLayoutDirection()
                        .frame(maxWidth: .infinity)
                }
                .audioPlayerPreparing(isPreparing)

                HStack(spacing: 10) {
                    AudioAirPlayButton(accent: player.palette.accent, size: 38)

                    bookRemainingFooterText
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 0)
                }
                .opacity(isPreparing ? 0 : 1)
            }

            Spacer(minLength: 8)
        }
    }

    private func inspectorSplitStage(
        activeTab: InspectorTab,
        metrics: AudioBookSplitGeometry,
        stageHeight: CGFloat
    ) -> some View {
        let resolvedTab = AudioFullPlayerLayout.resolvedInspectorTab(activeTab, hasChapters: hasChapters)
        return HStack(spacing: metrics.gapWidth) {
            ScrollView(.vertical, showsIndicators: false) {
                compactLeftPlaybackPane(metrics: metrics)
                    .frame(minHeight: stageHeight)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: metrics.leadingWidth)
            .frame(maxHeight: .infinity)

            AudioInspectorSurface(
                player: player,
                selectedTab: Binding(
                    get: { resolvedTab },
                    set: { openInspectorTab = $0 }
                )
            )
            .frame(width: metrics.trailingWidth)
            .frame(maxHeight: .infinity)
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func compactLeftPlaybackPane(metrics: AudioBookSplitGeometry) -> some View {
        let transportDensity = AudioTransportControls.density(
            forPaneWidth: metrics.leadingWidth,
            preferCompactBelow: 460
        )
        return VStack(spacing: 0) {
            Spacer(minLength: 8)

            VStack(spacing: 22) {
                AudioPlayerCover(player: player, cornerRadius: 20, shadowRadius: 26)
                    .frame(width: metrics.splitCoverSide, height: metrics.splitCoverSide)

                AudioPlayerTitleBlock(player: player, alignment: .center, spacing: 5, titleFont: .title3.weight(.bold))
                    .padding(.horizontal, 8)

                VStack(spacing: 16) {
                    AudioScrubberSection(player: player)
                        .mediaLayoutDirection()
                    AudioTransportControls(player: player, density: transportDensity)
                        .mediaLayoutDirection()
                }
                .frame(maxWidth: 460)
                .audioPlayerPreparing(isPreparing)
            }

            Spacer(minLength: 8)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var bookRemainingFooterText: some View {
        let formatted = AudioFullPlayerView.compactDurationLabel(
            player.effectiveBookRemainingSeconds,
            locale: locale
        )
        if !formatted.isEmpty {
            Text(.detailAudiobookLeftInBook(formatted))
                .monospacedDigit()
        }
    }
}
#endif
