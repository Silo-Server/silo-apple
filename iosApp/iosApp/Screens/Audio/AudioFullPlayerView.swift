import SwiftUI

#if !os(tvOS)
/// Pure layout selector for `AudioFullPlayerView` across standard phones,
/// folded iPhone Duo (`466 x 678`), Open iPhone Duo landscape (`951 x 669`),
/// and half-folded tabletop posture.
enum AudioFullPlayerLayout {
    enum Mode: Equatable {
        case portrait
        case foldedStatusColumn
        case splitLandscape
        case tabletop
    }

    enum InspectorTab: Hashable {
        case chapters
        case sleep
        case speed
    }

    static func availableInspectorTabs(hasChapters: Bool) -> [InspectorTab] {
        hasChapters ? [.chapters, .sleep, .speed] : [.sleep, .speed]
    }

    /// Resolves `selected` against current chapter availability so callers can
    /// persist the fallback tab and avoid snapping back if chapters later load.
    static func resolvedInspectorTab(_ selected: InspectorTab, hasChapters: Bool) -> InspectorTab {
        let available = availableInspectorTabs(hasChapters: hasChapters)
        return available.contains(selected) ? selected : (available.first ?? .sleep)
    }

    static let splitMinimumWidth: CGFloat = 760

    #if os(iOS)
    static let foldedControlsButtonSize: CGFloat = 44
    static let foldedControlsSpacing: CGFloat = 4
    static let foldedControlsVerticalPadding: CGFloat = 4

    /// Vertical footprint measured up from the bottom edge of the folded
    /// iPhone Duo status column (`126pt`), keeping Minimize and Stop well
    /// below any active Now Playing Live Activity in the Dynamic Island.
    static var foldedControlsOccupiedBottomHeight: CGFloat {
        foldedControlsButtonSize * 2
            + foldedControlsSpacing
            + foldedControlsVerticalPadding * 2
            + StatusColumnBar.bottomMargin
    }
    #endif

    static func mode(
        size: CGSize,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?,
        hasStatusColumn: Bool,
        hasTabletop: Bool
    ) -> Mode {
        if hasTabletop { return .tabletop }
        if horizontalSizeClass == .regular,
           verticalSizeClass == .regular,
           size.width >= splitMinimumWidth,
           size.width > size.height {
            return .splitLandscape
        }
        if hasStatusColumn && horizontalSizeClass == .compact {
            return .foldedStatusColumn
        }
        return .portrait
    }
}
#endif

/// Full-screen Now Playing surface for audiobooks. PlexAmp-inspired:
/// a cover-tinted drifting mesh backdrop, oversized artwork that
/// breathes with play state, a slim chapter-ticked scrubber, and an
/// accent color pulled from the cover driving the transport controls.
struct AudioFullPlayerView: View {
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var containerSize: CGSize = .zero
    @State private var statusColumn: StatusColumnLayout?
    @State private var tabletopLayout: PlayerTabletopLayout?
    #endif
    @State private var showChapters = false

    var body: some View {
        let player = audioStore.player
        ZStack {
            AudioPlayerBackground(palette: player.palette, isPlaying: player.isPlaying)
            content(player: player)
        }
        #if os(iOS)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        .onGeometryChange(for: StatusColumnLayout?.self) { proxy in
            StatusColumnLayout(safeArea: proxy.safeAreaInsets)
        } action: { statusColumn = $0 }
        .onPlayerTabletopLayoutChange { tabletopLayout = $0 }
        #endif
        #if os(tvOS)
        .onExitCommand {
            minimize()
        }
        #endif
        .sheet(isPresented: $showChapters) {
            AudioChaptersSheet(player: player)
        }
    }

    private func minimize() {
        audioStore.dismissFullPlayer()
        dismiss()
    }

    /// "1×", "1.25×", "0.75×": up to two decimals with trailing zeros dropped,
    /// in the app's language ("1,25×" in German). Shared by the rate menus on
    /// every platform.
    static func rateLabel(_ rate: Double, locale: Locale = AppLanguage.formattingLocale) -> String {
        LocaleFormat.rate(rate, locale: locale)
    }

    private func stop(player: AudioPlayerViewModel) {
        Task {
            await player.close()
            minimize()
        }
    }

    @ViewBuilder
    private func content(player: AudioPlayerViewModel) -> some View {
        #if os(tvOS)
        if player.isLoading {
            startingIndicator
        } else if let error = player.error {
            ErrorView(
                state: error,
                onRetry: { audioStore.retryLastRequest() },
                onGoBack: { audioStore.dismissFullPlayer() }
            )
        } else if player.hasActiveSession {
            TVPlayerLayout(
                player: player,
                onShowChapters: { showChapters = true },
                onStop: { stop(player: player) }
            )
        } else {
            noSessionState
        }
        #else
        // With a caller preview the player opens on its final layout (cover,
        // title, author) and only the controls wait for the session.
        if let error = player.error, !player.isLoading {
            ErrorView(
                state: error,
                onRetry: { audioStore.retryLastRequest() },
                onGoBack: { audioStore.dismissFullPlayer() }
            )
        } else if player.hasActiveSession || (player.isLoading && player.loadingPreview != nil) {
            #if os(iOS)
            switch AudioFullPlayerLayout.mode(
                size: containerSize,
                horizontalSizeClass: horizontalSizeClass,
                verticalSizeClass: verticalSizeClass,
                hasStatusColumn: statusColumn != nil,
                hasTabletop: tabletopLayout != nil
            ) {
            case .tabletop:
                if let tabletopLayout {
                    TabletopAudioPlayerLayout(
                        player: player,
                        tabletop: tabletopLayout,
                        isPreparing: player.isLoading,
                        onShowChapters: { showChapters = true },
                        onMinimize: minimize,
                        onStop: { stop(player: player) }
                    )
                } else {
                    PortraitPlayerLayout(
                        player: player,
                        isPreparing: player.isLoading,
                        onShowChapters: { showChapters = true },
                        onMinimize: minimize,
                        onStop: { stop(player: player) }
                    )
                }
            case .splitLandscape:
                SplitAudioPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    onMinimize: minimize,
                    onStop: { stop(player: player) }
                )
            case .foldedStatusColumn:
                PortraitPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    statusColumn: statusColumn,
                    onShowChapters: { showChapters = true },
                    onMinimize: minimize,
                    onStop: { stop(player: player) }
                )
            case .portrait:
                PortraitPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    onShowChapters: { showChapters = true },
                    onMinimize: minimize,
                    onStop: { stop(player: player) }
                )
            }
            #else
            PortraitPlayerLayout(
                player: player,
                isPreparing: player.isLoading,
                onShowChapters: { showChapters = true },
                onMinimize: minimize,
                onStop: { stop(player: player) }
            )
            #endif
        } else if player.isLoading {
            startingIndicator
        } else {
            noSessionState
        }
        #endif
    }

    private var startingIndicator: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text(.audiobookPlayerStarting)
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSessionState: some View {
        EmptyStateView(
            icon: "headphones",
            title: AppLanguage.string(.audiobookPlayerNoSession, locale: locale),
            subtitle: nil
        )
    }
}

// MARK: - iPhone / iPad / Mac layout

#if !os(tvOS)
private struct PortraitPlayerLayout: View {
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
    /// `StatusColumnBar.bottomMargin`) so Minimize and Stop never collide with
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
                .frame(width: StatusColumnBar.pillWidth)
                .siloGlass(in: Capsule())
                .padding(.bottom, StatusColumnBar.bottomMargin)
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

            AudioOptionsRow(player: player, onShowChapters: onShowChapters)
                .padding(.top, isFoldedColumn ? 16 : 26)
        }
        .opacity(isPreparing ? 0 : 1)
        .allowsHitTesting(!isPreparing)
        .accessibilityHidden(isPreparing)
        .overlay {
            if isPreparing {
                ProgressView()
                    .controlSize(.large)
                    .accessibilityLabel(Text(.audiobookPlayerStarting))
            }
        }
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
        AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 20)
            .shadow(color: .black.opacity(0.55), radius: 28, y: 14)
            .scaleEffect(coverScale)
            .animation(
                reduceMotion ? nil : SiloTheme.springAnimation,
                value: player.isPlaying
            )
    }

    private var coverScale: CGFloat {
        if reduceMotion { return 1 }
        return player.isPlaying ? 1 : 0.92
    }

    private var titleBlock: some View {
        VStack(spacing: 6) {
            Text(player.title)
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let subtitle = player.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
            }

            if let chapter = player.currentChapter {
                Text(chapter.displayTitle(locale: locale))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(player.palette.accent.opacity(0.9))
                    .lineLimit(1)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 8)
    }
}

/// Shared speed / sleep / chapters option chips used by portrait and tabletop
/// audiobook player layouts.
private struct AudioOptionsRow: View {
    let player: AudioPlayerViewModel
    let onShowChapters: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(AudioPlayerViewModel.availableRates, id: \.self) { rate in
                    Button(AudioFullPlayerView.rateLabel(rate)) {
                        player.setPlaybackRate(rate)
                    }
                }
            } label: {
                AudioOptionChip(
                    title: Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate)),
                    systemImage: "speedometer",
                    isActive: player.playbackRate != 1.0,
                    accent: player.palette.accent
                )
            }
            .accessibilityLabel(Text(.audiobookSpeedTitle))
            .accessibilityValue(AudioFullPlayerView.rateLabel(player.playbackRate))

            Menu {
                Button(.audiobookSleepTimerOff) { player.sleepTimer.cancel() }
                Button(.audiobookSleepTimerMinutesShort(15)) { player.sleepTimer.start(minutes: 15) }
                Button(.audiobookSleepTimerMinutesShort(30)) { player.sleepTimer.start(minutes: 30) }
                Button(.audiobookSleepTimerMinutesShort(60)) { player.sleepTimer.start(minutes: 60) }
            } label: {
                AudioOptionChip(
                    title: player.sleepTimer.isActive
                        ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds))
                        : Text(.audiobookSleepTimerButton),
                    systemImage: player.sleepTimer.isActive ? "moon.fill" : "moon",
                    isActive: player.sleepTimer.isActive,
                    accent: player.palette.accent
                )
            }
            .accessibilityLabel(Text(.audiobookSleepTimerTitle))
            .accessibilityValue(
                player.sleepTimer.isActive
                    ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds))
                    : Text(.audiobookSleepTimerOff)
            )

            if !player.chapters.isEmpty {
                Button(action: onShowChapters) {
                    AudioOptionChip(
                        title: Text(.audiobookChaptersOpen),
                        systemImage: "list.bullet",
                        isActive: false,
                        accent: player.palette.accent
                    )
                }
                .accessibilityLabel(Text(.audiobookChaptersOpen))
            }
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
    }
}

#if os(iOS)
// MARK: - Open iPhone Duo two-pane landscape layout

/// Two-pane Plexamp-style audiobook player for Open iPhone Duo landscape
/// (`951 x 669pt`): left pane holds cover, title, chapter-ticked scrubber, and
/// transport; right glass inspector holds live Chapters, Sleep Timer, and Speed.
private struct SplitAudioPlayerLayout: View {
    typealias InspectorTab = AudioFullPlayerLayout.InspectorTab

    let player: AudioPlayerViewModel
    var isPreparing = false
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedTab: InspectorTab = .chapters

    private var hasChapters: Bool {
        !player.chapters.isEmpty
    }

    private var availableTabs: [InspectorTab] {
        AudioFullPlayerLayout.availableInspectorTabs(hasChapters: hasChapters)
    }

    private var activeTab: InspectorTab {
        AudioFullPlayerLayout.resolvedInspectorTab(selectedTab, hasChapters: hasChapters)
    }

    var body: some View {
        HStack(spacing: 24) {
            leftPaneContainer
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            rightInspectorPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .onChange(of: hasChapters, initial: true) { _, currentHasChapters in
            let resolved = AudioFullPlayerLayout.resolvedInspectorTab(
                selectedTab,
                hasChapters: currentHasChapters
            )
            if selectedTab != resolved {
                selectedTab = resolved
            }
        }
    }

    @ViewBuilder
    private var leftPaneContainer: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollView(.vertical, showsIndicators: false) {
                leftPane
            }
            .scrollBounceBehavior(.basedOnSize)
        } else {
            leftPane
        }
    }

    private var leftPane: some View {
        VStack(spacing: 0) {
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

            Spacer(minLength: 12)

            AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 20)
                .frame(maxWidth: 240, maxHeight: 240)
                .shadow(color: .black.opacity(0.55), radius: 26, y: 12)
                .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)

            Spacer(minLength: 16)

            VStack(spacing: 5) {
                Text(player.title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let subtitle = player.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let chapter = player.currentChapter {
                    Text(chapter.displayTitle(locale: locale))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(player.palette.accent.opacity(0.95))
                        .lineLimit(1)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 8)

            Spacer(minLength: 16)

            VStack(spacing: 16) {
                AudioScrubberSection(player: player)
                    .mediaLayoutDirection()
                AudioTransportControls(player: player, compact: true)
                    .mediaLayoutDirection()
            }
            .opacity(isPreparing ? 0 : 1)
            .allowsHitTesting(!isPreparing)
            .overlay {
                if isPreparing {
                    ProgressView().controlSize(.large)
                }
            }

            Spacer(minLength: 8)
        }
    }

    private var rightInspectorPane: some View {
        VStack(spacing: 0) {
            inspectorSegmentedBar
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

            Divider()
                .overlay(Color.white.opacity(0.08))

            Group {
                switch activeTab {
                case .chapters:
                    liveChaptersList
                case .sleep:
                    sleepTimerPanel
                case .speed:
                    speedPanel
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
                .overlay(Color.white.opacity(0.08))

            quickStatusFooter
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .siloGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous), tint: .black.opacity(0.24))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        )
    }

    private var inspectorSegmentedBar: some View {
        HStack(spacing: 6) {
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
                    .padding(.vertical, 9)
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
        case .speed: Text(.audiobookSpeedTitle)
        }
    }

    private var liveChaptersList: some View {
        let currentID = player.currentChapter?.id
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 4) {
                    ForEach(Array(player.chapters.enumerated()), id: \.element.id) { offset, chapter in
                        let isCurrent = chapter.id == currentID
                        Button {
                            player.jumpToChapter(chapter)
                        } label: {
                            HStack(spacing: 12) {
                                if isCurrent {
                                    Image(systemName: "waveform")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(player.palette.accent)
                                        .frame(width: 24)
                                } else {
                                    Text(verbatim: LocaleFormat.integer(offset + 1))
                                        .font(.footnote.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24)
                                }

                                Text(chapter.displayTitle(locale: locale))
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? player.palette.accent : Color.siloOnSurface)
                                    .lineLimit(1)

                                Spacer(minLength: 8)

                                Text(PlayerTimeFormatter.formatHMS(chapter.startSeconds))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background {
                                if isCurrent {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(player.palette.accent.opacity(0.14))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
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
            .onChange(of: currentID) { _, newID in
                if let newID {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    private var sleepTimerPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 18) {
                Image(systemName: player.sleepTimer.isActive ? "moon.fill" : "moon")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(player.sleepTimer.isActive ? player.palette.accent : Color.siloSecondaryText)

                if player.sleepTimer.isActive {
                    Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds))
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(player.palette.accent)
                } else {
                    Text(.audiobookSleepTimerOff)
                        .font(.headline)
                        .foregroundStyle(Color.siloSecondaryText)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    sleepPresetButton(title: Text(.audiobookSleepTimerOff), isActive: !player.sleepTimer.isActive) {
                        player.sleepTimer.cancel()
                    }
                    ForEach([15, 30, 60], id: \.self) { minutes in
                        sleepPresetButton(title: Text(.audiobookSleepTimerMinutesShort(minutes)), isActive: false) {
                            player.sleepTimer.start(minutes: minutes)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .padding(.vertical, 20)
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
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isActive ? player.palette.accent : Color.white.opacity(0.08))
                )
        }
        .buttonStyle(.plain)
    }

    private var speedPanel: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 18) {
                Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate))
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(player.palette.accent)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 10)], spacing: 10) {
                    ForEach(AudioPlayerViewModel.availableRates, id: \.self) { rate in
                        let isSelected = abs(player.playbackRate - rate) < 0.001
                        Button {
                            player.setPlaybackRate(rate)
                        } label: {
                            Text(verbatim: AudioFullPlayerView.rateLabel(rate))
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
                .padding(.horizontal, 20)
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var quickStatusFooter: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { selectedTab = .speed }
            } label: {
                AudioOptionChip(
                    title: Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate)),
                    systemImage: "speedometer",
                    isActive: player.playbackRate != 1.0,
                    accent: player.palette.accent
                )
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.snappy(duration: 0.2)) { selectedTab = .sleep }
            } label: {
                AudioOptionChip(
                    title: player.sleepTimer.isActive
                        ? Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds))
                        : Text(.audiobookSleepTimerButton),
                    systemImage: player.sleepTimer.isActive ? "moon.fill" : "moon",
                    isActive: player.sleepTimer.isActive,
                    accent: player.palette.accent
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Tabletop half-folded layout

/// Tabletop audiobook posture for half-folded iPhone Duo (`669 x 951pt`):
/// upper screen displays cover artwork and Now Listening metadata above the
/// crease; lower screen presents a tactile playback deck below the crease.
private struct TabletopAudioPlayerLayout: View {
    let player: AudioPlayerViewModel
    let tabletop: PlayerTabletopLayout
    var isPreparing = false
    let onShowChapters: () -> Void
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let upperHeight = max(0, tabletop.videoMaxY - frame.minY)
            let creaseGap = max(0, tabletop.controlsMinY - tabletop.videoMaxY)

            VStack(spacing: 0) {
                upperPane(height: upperHeight)
                    .frame(maxWidth: .infinity)
                    .frame(height: upperHeight)

                Spacer()
                    .frame(height: creaseGap)

                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        ScrollView(.vertical, showsIndicators: false) {
                            lowerDeck
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        lowerDeck
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func upperPane(height: CGFloat) -> some View {
        let coverSide = min(max(height * 0.56, 120), 210)
        return VStack(spacing: 0) {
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
            .padding(.horizontal, 20)
            .padding(.top, 10)

            Spacer(minLength: 8)

            HStack(spacing: 24) {
                AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 18)
                    .frame(width: coverSide, height: coverSide)
                    .shadow(color: .black.opacity(0.55), radius: 24, y: 12)
                    .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                    .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)

                VStack(alignment: .leading, spacing: 6) {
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
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(player.palette.accent)
                            .lineLimit(2)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 28)

            Spacer(minLength: 12)
        }
    }

    private var lowerDeck: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 8)

            AudioScrubberSection(player: player)
                .mediaLayoutDirection()
                .padding(.horizontal, 28)

            AudioTransportControls(player: player)
                .mediaLayoutDirection()

            AudioOptionsRow(player: player, onShowChapters: onShowChapters)

            Spacer(minLength: 16)
        }
        .opacity(isPreparing ? 0 : 1)
        .allowsHitTesting(!isPreparing)
        .overlay {
            if isPreparing {
                ProgressView().controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color.black.opacity(0.28))
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        )
    }
}
#endif

/// Small translucent capsule used for the secondary controls row.
private struct AudioOptionChip: View {
    let title: Text
    let systemImage: String
    let isActive: Bool
    let accent: Color

    var body: some View {
        Label { title } icon: { Image(systemName: systemImage) }
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(isActive ? accent : Color.siloOnSurface)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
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

// MARK: - tvOS layout

#if os(tvOS)
private struct TVPlayerLayout: View {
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

                    Text(player.title)
                        .font(.siloTitle)
                        .lineLimit(2)

                    if let subtitle = player.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.siloBody)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let chapter = player.currentChapter {
                        Text(chapter.displayTitle(locale: locale))
                            .font(.siloCaption)
                            .foregroundStyle(player.palette.accent.opacity(0.9))
                            .lineLimit(1)
                            .padding(.top, 6)
                    }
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
                        ForEach(AudioPlayerViewModel.availableRates, id: \.self) { rate in
                            Button(AudioFullPlayerView.rateLabel(rate)) {
                                player.setPlaybackRate(rate)
                            }
                        }
                    } label: {
                        Label(AudioFullPlayerView.rateLabel(player.playbackRate), systemImage: "speedometer")
                    }
                    .accessibilityLabel(Text(.audiobookSpeedTitle))

                    Menu {
                        Button(.audiobookSleepTimerOff) { player.sleepTimer.cancel() }
                        Button(.audiobookSleepTimerMinutesShort(15)) { player.sleepTimer.start(minutes: 15) }
                        Button(.audiobookSleepTimerMinutesShort(30)) { player.sleepTimer.start(minutes: 30) }
                        Button(.audiobookSleepTimerMinutesShort(60)) { player.sleepTimer.start(minutes: 60) }
                    } label: {
                        Label {
                            if player.sleepTimer.isActive {
                                Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds))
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

// MARK: - Scrubber

/// Slim PlexAmp-style progress bar with chapter tick marks, an
/// accent-gradient fill, and drag-to-scrub on touch platforms. Time
/// labels show elapsed and remaining; while scrubbing they preview the
/// drag target.
private struct AudioScrubberSection: View {
    let player: AudioPlayerViewModel

    @State private var scrubTime: Double?

    private var displayedTime: Double {
        scrubTime ?? player.currentTime
    }

    private var fraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(max(displayedTime / player.duration, 0), 1)
    }

    private var trackHeight: CGFloat {
        #if os(tvOS)
        10
        #else
        scrubTime == nil ? 6 : 10
        #endif
    }

    var body: some View {
        VStack(spacing: 10) {
            track

            HStack {
                Text(PlayerTimeFormatter.formatHMS(displayedTime))
                Spacer()
                Text("-" + PlayerTimeFormatter.formatHMS(max(0, player.duration - displayedTime)))
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.audiobookPlayerPlaybackPosition))
        .accessibilityValue(Text(.playerProgressPositionState(
            PlayerTimeFormatter.formatHMS(displayedTime),
            PlayerTimeFormatter.formatHMS(player.duration)
        )))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skipForward()
            case .decrement: player.skipBackward()
            @unknown default: break
            }
        }
    }

    private var track: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.white.opacity(0.16))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                player.palette.accent.opacity(0.75),
                                player.palette.accent,
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(
                        width: max(trackHeight, geo.size.width * fraction),
                        height: trackHeight
                    )

                chapterTicks(width: geo.size.width)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            #if !os(tvOS)
            .contentShape(Rectangle())
            .gesture(scrubGesture(trackWidth: geo.size.width))
            .scrubTickFeedback(tickTimes: chapterTickTimes, scrubTime: scrubTime)
            #endif
        }
        .frame(height: 30)
        .animation(.easeOut(duration: 0.15), value: trackHeight)
    }

    /// The first chapter opens the book, so it gets no tick mark.
    private var tickedChapters: ArraySlice<AudioPlaybackChapter> {
        player.chapters.dropFirst()
    }

    @ViewBuilder
    private func chapterTicks(width: CGFloat) -> some View {
        if player.duration > 0 {
            ForEach(tickedChapters) { chapter in
                Rectangle()
                    .fill(.black.opacity(0.45))
                    .frame(width: 1.5, height: trackHeight)
                    .offset(x: width * (chapter.startSeconds / player.duration))
            }
        }
    }

    #if !os(tvOS)
    private var chapterTickTimes: [Double] {
        tickedChapters.map(\.startSeconds)
    }

    private func scrubGesture(trackWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard player.duration > 0, trackWidth > 0 else { return }
                let fraction = min(max(value.location.x / trackWidth, 0), 1)
                scrubTime = fraction * player.duration
            }
            .onEnded { _ in
                if let scrubTime {
                    player.seek(to: scrubTime)
                }
                scrubTime = nil
            }
    }
    #endif
}

// MARK: - Transport

#if !os(tvOS)
/// Five-button transport row with the oversized accent play button.
private struct AudioTransportControls: View {
    let player: AudioPlayerViewModel
    var compact: Bool = false

    private var buttonSpacing: CGFloat { compact ? 14 : 28 }
    private var chapterButtonSize: CGFloat { compact ? 38 : 44 }
    private var skipButtonSize: CGFloat { compact ? 42 : 50 }
    private var playButtonSize: CGFloat { compact ? 70 : 82 }

    var body: some View {
        HStack(spacing: buttonSpacing) {
            Button {
                player.previousChapter()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.title3)
                    .frame(width: chapterButtonSize, height: chapterButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(.audiobookTransportPreviousChapter))

            Button {
                player.skipBackward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    .font(compact ? .title2 : .title)
                    .frame(width: skipButtonSize, height: skipButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward))

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(player.palette.accent)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 28 : 32, weight: .heavy))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                }
                .frame(width: playButtonSize, height: playButtonSize)
                .shadow(color: player.palette.accent.opacity(0.35), radius: 16, y: 6)
            }
            .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

            Button {
                player.skipForward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: player.skipIntervals.forward))
                    .font(compact ? .title2 : .title)
                    .frame(width: skipButtonSize, height: skipButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))

            Button {
                player.nextChapter()
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.title3)
                    .frame(width: chapterButtonSize, height: chapterButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(.audiobookTransportNextChapter))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
    }
}
#endif
