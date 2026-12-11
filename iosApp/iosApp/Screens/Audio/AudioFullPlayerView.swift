import SwiftUI
#if os(iOS)
import UIKit
#endif

#if !os(tvOS)
/// Pure layout selector for `AudioFullPlayerView` across standard phones,
/// folded iPhone Duo (`466 x 678`), Tent Mode (`678 x 466`), Open iPhone Duo /
/// iPad portrait (`669 x 951` and `834-1032 x 1194-1376`), Open iPhone Duo /
/// iPad landscape (`951 x 669` flat or Book vertical fold and `1024-1376 x 768-1032`),
/// and half-folded tabletop posture.
enum AudioFullPlayerLayout {
    enum Mode: Equatable {
        case portrait
        case foldedStatusColumn
        case tentLandscape
        case expandedPortrait
        case splitLandscape
        case tabletop
    }

    enum InspectorTab: Hashable {
        case chapters
        case sleep
        case speed
    }

    enum TabletopDeckTab: Hashable {
        case playback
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

    static func availableTabletopDeckTabs(hasChapters: Bool) -> [TabletopDeckTab] {
        hasChapters ? [.playback, .chapters, .sleep, .speed] : [.playback, .sleep, .speed]
    }

    static func resolvedTabletopDeckTab(_ selected: TabletopDeckTab, hasChapters: Bool) -> TabletopDeckTab {
        let available = availableTabletopDeckTabs(hasChapters: hasChapters)
        return available.contains(selected) ? selected : .playback
    }

    static let splitMinimumWidth: CGFloat = 760
    static let expandedPortraitMinimumWidth: CGFloat = 580
    static let tentLandscapeMinimumWidth: CGFloat = 480
    static let tentLandscapeMaximumHeight: CGFloat = 520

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
            + StatusColumnLayout.bottomMargin
    }

    /// Unlocks landscape strictly for Tent Mode (cover display active with the
    /// hinge partially open and no active inner-display fold division), while
    /// keeping flat Closed Duo portrait-locked.
    static func allowsTentLandscape(
        isPhoneIdiom: Bool,
        isHingePartiallyOpen: Bool,
        hasActiveDivisionFold: Bool,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        guard isPhoneIdiom, isHingePartiallyOpen, !hasActiveDivisionFold else { return false }
        return horizontalSizeClass == .compact || verticalSizeClass == .compact
    }

    /// True on unfolded iPhone Duo landscape, where top-level player controls
    /// (Minimize, Chapters, dynamic Sleep/Speed menus, Stop) move into iOS
    /// 27.1+'s native vertical side toolbar instead of floating along the top.
    static func usesSplitSideToolbar(
        mode: Mode,
        verticalToolbarEdge: HorizontalEdge?,
        hasStatusColumn: Bool
    ) -> Bool {
        guard mode == .splitLandscape else { return false }
        return verticalToolbarEdge != nil || hasStatusColumn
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
        if horizontalSizeClass == .regular, verticalSizeClass == .regular {
            if size.width >= splitMinimumWidth, size.width > size.height {
                return .splitLandscape
            }
            if size.height >= size.width, size.width >= expandedPortraitMinimumWidth {
                return .expandedPortrait
            }
        }
        if size.width > size.height,
           size.width >= tentLandscapeMinimumWidth,
           (size.height <= tentLandscapeMaximumHeight || verticalSizeClass == .compact) {
            return .tentLandscape
        }
        if hasStatusColumn && horizontalSizeClass == .compact {
            return .foldedStatusColumn
        }
        return .portrait
    }
}

#if os(iOS)
/// Pure geometry solver for `SplitAudioPlayerLayout` across Open iPhone Duo
/// flat landscape (`951 x 669`), Open Duo Book Mode (vertical fold), and iPad
/// 11"/13" landscape. Caps inspector width so iPad panes stay well-proportioned
/// and guarantees both Cinema and Inspector modes clear any vertical hinge.
struct AudioBookSplitGeometry: Equatable {
    let leadingWidth: CGFloat
    let gapWidth: CGFloat
    let trailingWidth: CGFloat
    let cinemaCoverSide: CGFloat
    let splitCoverSide: CGFloat

    static let horizontalMargin: CGFloat = 24
    static let defaultGap: CGFloat = 24
    static let inspectorMinWidth: CGFloat = 332
    static let inspectorMaxWidth: CGFloat = 396

    static func resolve(
        containerSize: CGSize,
        activeVerticalFold: ActiveFoldDivision?,
        showsInspector: Bool
    ) -> AudioBookSplitGeometry {
        let availableWidth = max(0, containerSize.width - horizontalMargin * 2)
        let verticalFold = activeVerticalFold?.orientation == .vertical ? activeVerticalFold : nil

        let leadingWidth: CGFloat
        let gapWidth: CGFloat
        let trailingWidth: CGFloat

        if let fold = verticalFold {
            // Treat the fold edges minus clearance as hard bounds so neither
            // pane can ever cross the physical hinge, even for asymmetric folds.
            let leadingBound = max(0, (fold.frame.minX - horizontalMargin - ActiveFoldDivision.clearance).rounded(.down))
            let trailingStart = (fold.frame.maxX + ActiveFoldDivision.clearance).rounded(.up)
            let trailingBound = max(0, (containerSize.width - horizontalMargin - trailingStart).rounded(.down))
            let computedGap = max(defaultGap, trailingStart - (horizontalMargin + leadingBound))
            leadingWidth = leadingBound
            gapWidth = computedGap
            trailingWidth = showsInspector ? min(inspectorMaxWidth, trailingBound) : trailingBound
        } else if showsInspector {
            let targetInspector = min(
                inspectorMaxWidth,
                max(inspectorMinWidth, ((availableWidth - defaultGap) * 0.44).rounded(.down))
            )
            let clampedInspector = min(targetInspector, max(240, (availableWidth * 0.48).rounded(.down)))
            trailingWidth = clampedInspector
            gapWidth = defaultGap
            leadingWidth = max(220, availableWidth - gapWidth - trailingWidth)
        } else {
            let cinemaGap: CGFloat = min(max((availableWidth * 0.045).rounded(), 28), 52)
            let coverColumn = min(max(min(containerSize.height * 0.50, availableWidth * 0.36), 220), 380)
            leadingWidth = coverColumn
            gapWidth = cinemaGap
            trailingWidth = max(240, min(520, availableWidth - coverColumn - cinemaGap))
        }

        let maxLeadingCover = max(0, leadingWidth - (verticalFold == nil ? 0 : 24))
        let cinemaCover = min(
            maxLeadingCover,
            min(max(min(containerSize.height * 0.48, maxLeadingCover), 220), 368)
        )
        let splitCover = min(
            maxLeadingCover,
            min(max(min(containerSize.height * 0.34, leadingWidth * 0.56), 176), 276)
        )

        return AudioBookSplitGeometry(
            leadingWidth: leadingWidth,
            gapWidth: gapWidth,
            trailingWidth: trailingWidth,
            cinemaCoverSide: cinemaCover,
            splitCoverSide: splitCover
        )
    }
}
#endif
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var geometry = AudioPlayerGeometrySnapshot.empty
    @State private var splitInspectorTab: AudioFullPlayerLayout.InspectorTab? = .chapters
    #endif
    @State private var showChapters = false

    #if os(iOS)
    private var currentLayoutMode: AudioFullPlayerLayout.Mode {
        AudioFullPlayerLayout.mode(
            size: geometry.size,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass,
            hasStatusColumn: geometry.statusColumn != nil,
            hasTabletop: geometry.tabletopLayout != nil
        )
    }
    #endif

    var body: some View {
        let player = audioStore.player
        #if os(iOS)
        NavigationStack {
            AudioFullPlayerNavigationHost(
                player: player,
                currentMode: currentLayoutMode,
                statusColumn: geometry.statusColumn,
                tabletopLayout: geometry.tabletopLayout,
                activeFoldDivision: geometry.activeFoldDivision,
                splitInspectorTab: $splitInspectorTab,
                onShowChapters: { showChapters = true },
                onMinimize: minimize,
                onStop: { stop(player: player) },
                onRetry: { audioStore.retryLastRequest() },
                onErrorGoBack: { audioStore.dismissFullPlayer() }
            )
        }
        .onGeometryChange(for: AudioPlayerGeometrySnapshot.self) { proxy in
            AudioPlayerGeometrySnapshot.from(proxy)
        } action: { newSnapshot in
            if geometry != newSnapshot {
                geometry = newSnapshot
            }
        }
        .sheet(isPresented: $showChapters) {
            AudioChaptersSheet(player: player)
        }
        #else
        ZStack {
            AudioPlayerBackground(palette: player.palette, isPlaying: player.isPlaying)
            content(player: player)
        }
        #if os(tvOS)
        .onExitCommand {
            minimize()
        }
        #endif
        .sheet(isPresented: $showChapters) {
            AudioChaptersSheet(player: player)
        }
        #endif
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

    static func compactDurationLabel(_ seconds: Double, locale: Locale) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        if seconds < 60 {
            return PlayerTimeFormatter.formatHMS(max(1, seconds), locale: locale)
        }
        let runtime = PlayerTimeFormatter.formatRuntime(seconds, locale: locale)
        if !runtime.isEmpty { return runtime }
        return PlayerTimeFormatter.formatHMS(seconds, locale: locale)
    }

    private func stop(player: AudioPlayerViewModel) {
        Task {
            await player.close()
            minimize()
        }
    }

    #if !os(iOS)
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
        if let error = player.error, !player.isLoading {
            ErrorView(
                state: error,
                onRetry: { audioStore.retryLastRequest() },
                onGoBack: { audioStore.dismissFullPlayer() }
            )
        } else if player.hasActiveSession || (player.isLoading && player.loadingPreview != nil) {
            PortraitPlayerLayout(
                player: player,
                isPreparing: player.isLoading,
                onShowChapters: { showChapters = true },
                onMinimize: minimize,
                onStop: { stop(player: player) }
            )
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
    #endif
}

#if os(iOS)
/// Single integer-rounded geometry snapshot read once on `AudioFullPlayerView`
/// so live-resize / rotation animations never trigger cascading subpixel
/// `@State` invalidations across four separate `.onGeometryChange` hooks.
private struct AudioPlayerGeometrySnapshot: Equatable {
    let size: CGSize
    let statusColumn: StatusColumnLayout?
    let activeFoldDivision: ActiveFoldDivision?
    let tabletopLayout: PlayerTabletopLayout?

    static let empty = AudioPlayerGeometrySnapshot(
        size: .zero,
        statusColumn: nil,
        activeFoldDivision: nil,
        tabletopLayout: nil
    )

    static func from(_ proxy: GeometryProxy) -> AudioPlayerGeometrySnapshot {
        let roundedSize = CGSize(
            width: proxy.size.width.rounded(),
            height: proxy.size.height.rounded()
        )
        let roundedSafeArea = EdgeInsets(
            top: proxy.safeAreaInsets.top.rounded(),
            leading: proxy.safeAreaInsets.leading.rounded(),
            bottom: proxy.safeAreaInsets.bottom.rounded(),
            trailing: proxy.safeAreaInsets.trailing.rounded()
        )
        let column = StatusColumnLayout(safeArea: roundedSafeArea)
        let fold = ActiveFoldDivision.from(proxy).flatMap {
            ActiveFoldDivision(
                containerSize: roundedSize,
                foldFrame: CGRect(
                    x: $0.frame.origin.x.rounded(),
                    y: $0.frame.origin.y.rounded(),
                    width: $0.frame.size.width.rounded(),
                    height: $0.frame.size.height.rounded()
                ),
                isActive: true
            )
        }
        let tabletop: PlayerTabletopLayout?
        #if canImport(SwiftUICore, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            let rawBounds = proxy.frame(in: .global)
            let bounds = CGRect(
                x: rawBounds.origin.x.rounded(),
                y: rawBounds.origin.y.rounded(),
                width: rawBounds.size.width.rounded(),
                height: rawBounds.size.height.rounded()
            )
            tabletop = proxy.reservedRegions(kind: .division).lazy.compactMap { region in
                let rawFold = region.frame.offsetBy(dx: rawBounds.minX, dy: rawBounds.minY)
                let roundedFold = CGRect(
                    x: rawFold.origin.x.rounded(),
                    y: rawFold.origin.y.rounded(),
                    width: rawFold.size.width.rounded(),
                    height: rawFold.size.height.rounded()
                )
                return PlayerTabletopLayout(
                    bounds: bounds,
                    fold: roundedFold,
                    isActive: region.isActive
                )
            }.first
        } else {
            tabletop = nil
        }
        #else
        tabletop = nil
        #endif
        return AudioPlayerGeometrySnapshot(
            size: roundedSize,
            statusColumn: column,
            activeFoldDivision: fold,
            tabletopLayout: tabletop
        )
    }
}

/// Hosted inside `AudioFullPlayerView`'s `NavigationStack` so
/// `\.siloVerticalToolbarEdge` reads the live iOS 27.1+ vertical bar edge and
/// attaches a single unified native Liquid Glass vertical menu (matching
/// `HomeView` / `TabTopBarActions`) on unfolded iPhone Duo landscape.
private struct AudioFullPlayerNavigationHost: View {
    let player: AudioPlayerViewModel
    let currentMode: AudioFullPlayerLayout.Mode
    let statusColumn: StatusColumnLayout?
    let tabletopLayout: PlayerTabletopLayout?
    let activeFoldDivision: ActiveFoldDivision?
    @Binding var splitInspectorTab: AudioFullPlayerLayout.InspectorTab?
    let onShowChapters: () -> Void
    let onMinimize: () -> Void
    let onStop: () -> Void
    let onRetry: () -> Void
    let onErrorGoBack: () -> Void

    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private var hasPlayableContent: Bool {
        (player.error == nil || player.isLoading)
            && (player.hasActiveSession || (player.isLoading && player.loadingPreview != nil))
    }

    private var usesSideToolbar: Bool {
        guard hasPlayableContent else { return false }
        return AudioFullPlayerLayout.usesSplitSideToolbar(
            mode: currentMode,
            verticalToolbarEdge: verticalToolbarEdge,
            hasStatusColumn: statusColumn != nil
        )
    }

    var body: some View {
        ZStack {
            AudioPlayerBackground(palette: player.palette, isPlaying: player.isPlaying)
            bodyContent
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .toolbar(usesSideToolbar ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            if usesSideToolbar {
                splitSideToolbarContent
            }
        }
    }

    @ViewBuilder
    private var bodyContent: some View {
        if let error = player.error, !player.isLoading {
            ErrorView(state: error, onRetry: onRetry, onGoBack: onErrorGoBack)
        } else if player.hasActiveSession || (player.isLoading && player.loadingPreview != nil) {
            switch currentMode {
            case .tabletop:
                if let tabletopLayout {
                    TabletopAudioPlayerLayout(
                        player: player,
                        tabletop: tabletopLayout,
                        isPreparing: player.isLoading,
                        onMinimize: onMinimize,
                        onStop: onStop
                    )
                } else {
                    PortraitPlayerLayout(
                        player: player,
                        isPreparing: player.isLoading,
                        onShowChapters: onShowChapters,
                        onMinimize: onMinimize,
                        onStop: onStop
                    )
                }
            case .splitLandscape:
                SplitAudioPlayerLayout(
                    player: player,
                    activeVerticalFold: activeFoldDivision?.orientation == .vertical ? activeFoldDivision : nil,
                    isPreparing: player.isLoading,
                    showsTopBar: !usesSideToolbar,
                    openInspectorTab: $splitInspectorTab,
                    onMinimize: onMinimize,
                    onStop: onStop
                )
            case .expandedPortrait:
                ExpandedPortraitAudioPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    onMinimize: onMinimize,
                    onStop: onStop
                )
            case .tentLandscape:
                TentAudioPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    onShowChapters: onShowChapters,
                    onMinimize: onMinimize,
                    onStop: onStop
                )
            case .foldedStatusColumn:
                PortraitPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    statusColumn: statusColumn,
                    onShowChapters: onShowChapters,
                    onMinimize: onMinimize,
                    onStop: onStop
                )
            case .portrait:
                PortraitPlayerLayout(
                    player: player,
                    isPreparing: player.isLoading,
                    onShowChapters: onShowChapters,
                    onMinimize: onMinimize,
                    onStop: onStop
                )
            }
        } else if player.isLoading {
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text(.audiobookPlayerStarting)
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyStateView(
                icon: "headphones",
                title: AppLanguage.string(.audiobookPlayerNoSession, locale: locale),
                subtitle: nil
            )
        }
    }

    /// Unified native vertical Liquid Glass pill matching `HomeView` /
    /// `TabTopBarActions`: hosts Minimize, optional Inspector toggle (Cinema
    /// Cover vs. Split card), and Stop inside one equidistant vertical capsule.
    @ToolbarContentBuilder
    private var splitSideToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onMinimize) {
                Label(.audiobookPlayerMinimize, systemImage: "chevron.down")
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))
        }
        .siloVisibilityPriority(.high)

        ToolbarItem(placement: .topBarTrailing) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) {
                    if splitInspectorTab == nil {
                        splitInspectorTab = AudioFullPlayerLayout.resolvedInspectorTab(
                            .chapters,
                            hasChapters: !player.chapters.isEmpty
                        )
                    } else {
                        splitInspectorTab = nil
                    }
                }
            } label: {
                Label(.optionsChapters, systemImage: "sidebar.right")
            }
            .tint(splitInspectorTab != nil ? player.palette.accent : nil)
            .accessibilityLabel(Text(.optionsChapters))
        }
        .siloVisibilityPriority(.high)

        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onStop) {
                Label(.audiobookPlayerStopListening, systemImage: "xmark")
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .siloVisibilityPriority(.high)
    }
}
#endif

// MARK: - Shared Helpers & Surfaces

/// Shared Sleep Timer menu options (Off, 15m, 30m, 60m, and End of Chapter).
private struct AudioSleepMenuContent: View {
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
private struct AudioSpeedMenuContent: View {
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
private struct AudioChapterSubtitleLine: View {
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

#if !os(tvOS)
#if os(iOS)
/// Concentric Liquid Glass surface matching the display bezel on iOS 26+ with
/// a continuous 28pt fallback on earlier OS versions.
private struct AudioConcentricGlassSurface: ViewModifier {
    var tintOpacity: Double = 0.24
    var minimumCornerRadius: CGFloat = 28

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let shape = ConcentricRectangle(
                corners: .concentric(minimum: .fixed(minimumCornerRadius)),
                isUniform: true
            )
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(tintOpacity))
        } else {
            let shape = RoundedRectangle(cornerRadius: minimumCornerRadius, style: .continuous)
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(tintOpacity))
                .overlay(
                    shape
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
        }
    }
}

/// Compact AirPlay audio output picker (prioritizing speakers and headphones).
private struct AudioAirPlayButton: View {
    let accent: Color
    var size: CGFloat = 38
    var showsBackground: Bool = true

    var body: some View {
        AirPlayRoutePicker(
            onPresentingRoutes: { _ in },
            prioritizesVideoDevices: false,
            tintColor: UIColor(Color.siloOnSurface),
            activeTintColor: UIColor(accent)
        )
        .frame(width: size, height: size)
        .background {
            if showsBackground {
                Circle()
                    .fill(.white.opacity(0.08))
                    .overlay(Circle().strokeBorder(Color.siloOutline, lineWidth: 1))
            }
        }
        .contentShape(Circle())
    }
}
#endif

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

            AudioChapterSubtitleLine(player: player, alignment: .center)
                .padding(.top, 2)
        }
        .padding(.horizontal, 8)
    }
}

/// Shared speed / sleep / chapters / AirPlay option chips used by portrait and
/// folded iPhone Duo audiobook player layouts.
private struct AudioOptionsRow: View {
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

#if os(iOS)
// MARK: - Tent Mode / Folded Landscape Nightstand Stage (Option A)

/// StandBy-inspired nightstand audiobook stage for Tent Mode (`678 x 466pt`):
/// oversized cover on the left, high-contrast metadata + sleep badge on the
/// right, and chunky low-mounted 3-button transport positioned near the table
/// edge so taps never tip the tented phone.
struct TentAudioPlayerLayout: View {
    let player: AudioPlayerViewModel
    var isPreparing = false
    let onShowChapters: () -> Void
    let onMinimize: () -> Void
    let onStop: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale

    private func coverSide(for size: CGSize) -> CGFloat {
        let byHeight = size.height * 0.72
        let byWidth = size.width * 0.36
        return min(max(min(byHeight, byWidth), 184), 296)
    }

    var body: some View {
        GeometryReader { proxy in
            let side = coverSide(for: proxy.size)
            HStack(spacing: 24) {
                VStack {
                    Spacer(minLength: 0)
                    AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 22)
                        .frame(width: side, height: side)
                        .shadow(color: .black.opacity(0.6), radius: 28, y: 14)
                        .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.94))
                        .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)
                    Spacer(minLength: 0)
                }

            VStack(alignment: .leading, spacing: 0) {
                topUtilityRow

                Spacer(minLength: 8)

                VStack(alignment: .leading, spacing: 5) {
                    Text(player.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(2)

                    if let subtitle = player.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    AudioChapterSubtitleLine(
                        player: player,
                        alignment: .leading,
                        font: .subheadline.weight(.semibold)
                    )
                    .padding(.top, 2)
                }

                Spacer(minLength: 10)

                VStack(spacing: 16) {
                    AudioScrubberSection(player: player)
                        .mediaLayoutDirection()

                    antiTipTransport
                        .mediaLayoutDirection()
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
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        }
    }

    private var topUtilityRow: some View {
        HStack(spacing: 8) {
            Menu {
                AudioSleepMenuContent(player: player)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: player.sleepTimer.isActive ? "moon.fill" : "moon")
                        .font(.footnote.weight(.semibold))
                    if player.sleepTimer.isActive {
                        Text(verbatim: PlayerTimeFormatter.formatCountdown(player.sleepTimer.remainingSeconds, locale: locale))
                            .font(.footnote.weight(.semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(player.sleepTimer.isActive ? player.palette.accent : Color.siloOnSurface)
                .padding(.horizontal, player.sleepTimer.isActive ? 12 : 0)
                .frame(minWidth: 40, minHeight: 40)
                .siloGlass(in: Capsule())
                .contentShape(Capsule())
            }
            .accessibilityLabel(Text(.audiobookSleepTimerTitle))

            Menu {
                AudioSpeedMenuContent(player: player, locale: locale)
            } label: {
                Text(verbatim: AudioFullPlayerView.rateLabel(player.playbackRate, locale: locale))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(player.playbackRate != 1.0 ? player.palette.accent : Color.siloOnSurface)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .siloGlass(in: Capsule())
                    .contentShape(Capsule())
            }
            .accessibilityLabel(Text(.audiobookSpeedTitle))

            Spacer(minLength: 0)

            if !player.chapters.isEmpty {
                Button(action: onShowChapters) {
                    Image(systemName: "list.bullet")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.siloOnSurface)
                        .frame(width: 40, height: 40)
                        .siloGlass(in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel(Text(.audiobookChaptersOpen))
            }

            Button(action: onMinimize) {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerMinimize))

            Button(action: onStop) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 40, height: 40)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(Text(.audiobookPlayerStopListening))
        }
        .buttonStyle(.plain)
        .menuStyle(.button)
    }

    /// Chunky 3-button transport anchored low so nightstand taps press into
    /// the surface instead of tipping the tented phone.
    private var antiTipTransport: some View {
        HStack(spacing: 24) {
            Button {
                player.skipBackward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 58, height: 58)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.backward, seconds: player.skipIntervals.backward))

            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(player.palette.accent)
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 32, weight: .heavy))
                        .foregroundStyle(Color.black.opacity(0.85))
                        .contentTransition(.symbolEffect(.replace.magic(fallback: .replace)))
                }
                .frame(width: 82, height: 82)
                .shadow(color: player.palette.accent.opacity(0.4), radius: 18, y: 6)
            }
            .accessibilityLabel(player.isPlaying ? Text(.playerAudioPause) : Text(.playerAudioPlay))

            Button {
                player.skipForward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.forward, seconds: player.skipIntervals.forward))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .frame(width: 58, height: 58)
                    .siloGlass(in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }
}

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

            AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 24)
                .frame(width: coverSide, height: coverSide)
                .shadow(color: .black.opacity(0.55), radius: 34, y: 16)
                .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)

            Spacer(minLength: 24)

            VStack(spacing: 7) {
                Text(player.title)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let subtitle = player.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                }

                AudioChapterSubtitleLine(
                    player: player,
                    alignment: .center,
                    font: .subheadline.weight(.medium)
                )
                .padding(.top, 2)
            }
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
                AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 24)
                    .frame(width: metrics.cinemaCoverSide, height: metrics.cinemaCoverSide)
                    .shadow(color: .black.opacity(0.6), radius: 36, y: 16)
                    .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                    .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)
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
                VStack(alignment: .leading, spacing: 8) {
                    Text(player.title)
                        .font((isLargeCanvas ? Font.title : Font.title2).weight(.bold))
                        .lineLimit(2)

                    if let subtitle = player.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    AudioChapterSubtitleLine(
                        player: player,
                        alignment: .leading,
                        font: .subheadline.weight(.semibold)
                    )
                    .padding(.top, 2)
                }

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
                AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 20)
                    .frame(width: metrics.splitCoverSide, height: metrics.splitCoverSide)
                    .shadow(color: .black.opacity(0.55), radius: 26, y: 12)
                    .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                    .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)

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

                    AudioChapterSubtitleLine(player: player, alignment: .center)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 8)

                VStack(spacing: 16) {
                    AudioScrubberSection(player: player)
                        .mediaLayoutDirection()
                    AudioTransportControls(player: player, density: transportDensity)
                        .mediaLayoutDirection()
                }
                .frame(maxWidth: 460)
                .opacity(isPreparing ? 0 : 1)
                .allowsHitTesting(!isPreparing)
                .accessibilityHidden(isPreparing)
                .overlay {
                    if isPreparing {
                        ProgressView().controlSize(.large)
                    }
                }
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

// MARK: - Shared Concentric Glass Inspector (Chapters / Sleep / Speed)

/// Reusable Concentric Liquid Glass inspector shared by Open Duo/iPad Landscape
/// and Open Duo/iPad Portrait inline drawers.
private struct AudioInspectorSurface: View {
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
private struct AudioInspectorChaptersList: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        let currentID = player.currentChapter?.id
        let currentIndex = player.currentChapterIndex
        let chapters = player.chapters
        let totalDuration = player.duration
        return ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 4) {
                    ForEach(Array(chapters.enumerated()), id: \.element.id) { offset, chapter in
                        let isCurrent = chapter.id == currentID
                        let isCompleted = AudioPlaybackTimeline.isChapterCompleted(
                            at: offset,
                            currentChapterIndex: currentIndex,
                            globalTime: player.currentTime,
                            in: chapters,
                            totalDuration: totalDuration
                        )
                        let durationText = AudioFullPlayerView.compactDurationLabel(
                            AudioPlaybackTimeline.chapterDuration(
                                at: offset,
                                in: chapters,
                                totalDuration: totalDuration
                            ),
                            locale: locale
                        )
                        Button {
                            player.jumpToChapter(chapter)
                        } label: {
                            HStack(spacing: 12) {
                                if isCurrent {
                                    Image(systemName: "waveform")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(player.palette.accent)
                                        .frame(width: 24)
                                        .accessibilityHidden(true)
                                } else if isCompleted {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(Color.siloSecondaryText.opacity(0.68))
                                        .frame(width: 24)
                                        .accessibilityHidden(true)
                                } else {
                                    Text(verbatim: LocaleFormat.integer(offset + 1, locale: locale))
                                        .font(.footnote.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24)
                                        .accessibilityHidden(true)
                                }

                                Text(chapter.displayTitle(locale: locale))
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(
                                        isCurrent
                                            ? player.palette.accent
                                            : (isCompleted ? Color.siloOnSurface.opacity(0.62) : Color.siloOnSurface)
                                    )
                                    .lineLimit(1)

                                Spacer(minLength: 8)

                                VStack(alignment: .trailing, spacing: 2) {
                                    if !durationText.isEmpty {
                                        Text(verbatim: durationText)
                                            .font(.caption.weight(.medium))
                                            .monospacedDigit()
                                            .foregroundStyle(
                                                isCurrent ? player.palette.accent.opacity(0.9) : Color.siloSecondaryText
                                            )
                                    }
                                    Text(verbatim: PlayerTimeFormatter.formatHMS(chapter.startSeconds, locale: locale))
                                        .font(.caption2)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background {
                                if isCurrent {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(player.palette.accent.opacity(0.14))
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(
                            isCurrent
                                ? Text(.playerChaptersA11YNowPlaying)
                                : (isCompleted ? Text(.detailAudiobookFinished) : Text(verbatim: ""))
                        )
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
private struct AudioInspectorSleepPanel: View {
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
private struct AudioInspectorSpeedPanel: View {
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
            AudioCoverArtView(urlString: player.posterUrl, cornerRadius: 20)
                .frame(width: coverSide, height: coverSide)
                .shadow(color: .black.opacity(0.6), radius: 28, y: 14)
                .scaleEffect(reduceMotion ? 1 : (player.isPlaying ? 1 : 0.93))
                .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: player.isPlaying)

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
private struct TabletopChapterProgressMeter: View {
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

/// Small translucent capsule used for the secondary controls row.
private struct AudioOptionChip: View {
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

                    AudioChapterSubtitleLine(
                        player: player,
                        alignment: .leading,
                        font: .siloCaption
                    )
                    .padding(.top, 6)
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

// MARK: - Scrubber

/// Slim PlexAmp-style progress bar with chapter tick marks, an
/// accent-gradient fill, and drag-to-scrub on touch platforms. Time
/// labels show elapsed and speed-adjusted remaining time; while scrubbing they
/// preview the drag target.
private struct AudioScrubberSection: View {
    let player: AudioPlayerViewModel

    @Environment(\.locale) private var locale
    @State private var scrubTime: Double?

    private var displayedTime: Double {
        scrubTime ?? player.currentTime
    }

    private var speedAdjustedRemaining: Double {
        AudioPlaybackTimeline.speedAdjustedDuration(
            max(0, player.duration - displayedTime),
            rate: player.playbackRate
        )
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
                Text(verbatim: PlayerTimeFormatter.formatHMS(displayedTime, locale: locale))
                Spacer()
                Text(verbatim: "-" + PlayerTimeFormatter.formatHMS(speedAdjustedRemaining, locale: locale))
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(.audiobookPlayerPlaybackPosition))
        .accessibilityValue(Text(.playerProgressPositionState(
            PlayerTimeFormatter.formatHMS(displayedTime, locale: locale),
            PlayerTimeFormatter.formatHMS(player.duration, locale: locale)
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
/// Adaptive transport row with the oversized accent play button.
/// Drops chapter-skip buttons on narrow asymmetric fold panes (`< 286pt`)
/// so controls never clip or cross a physical hinge.
struct AudioTransportControls: View {
    enum Density: Equatable {
        case regular
        case compact
        case narrow
    }

    static let regularMinimumWidth: CGFloat = 382
    static let compactMinimumWidth: CGFloat = 286
    static let narrowMinimumWidth: CGFloat = 152

    static func minimumWidth(for density: Density) -> CGFloat {
        switch density {
        case .regular: regularMinimumWidth
        case .compact: compactMinimumWidth
        case .narrow: narrowMinimumWidth
        }
    }

    static func density(forPaneWidth width: CGFloat, preferCompactBelow: CGFloat = regularMinimumWidth) -> Density {
        if width < compactMinimumWidth {
            return .narrow
        }
        if width < max(preferCompactBelow, regularMinimumWidth) {
            return .compact
        }
        return .regular
    }

    let player: AudioPlayerViewModel
    let density: Density

    init(player: AudioPlayerViewModel, compact: Bool = false) {
        self.player = player
        self.density = compact ? .compact : .regular
    }

    init(player: AudioPlayerViewModel, density: Density) {
        self.player = player
        self.density = density
    }

    private var showsChapterButtons: Bool { density != .narrow }
    private var buttonSpacing: CGFloat {
        switch density {
        case .regular: 28
        case .compact: 14
        case .narrow: 12
        }
    }
    private var chapterButtonSize: CGFloat { density == .compact ? 38 : 44 }
    private var skipButtonSize: CGFloat {
        switch density {
        case .regular: 50
        case .compact: 42
        case .narrow: 36
        }
    }
    private var playButtonSize: CGFloat {
        switch density {
        case .regular: 82
        case .compact: 70
        case .narrow: 56
        }
    }
    private var playIconSize: CGFloat {
        switch density {
        case .regular: 32
        case .compact: 28
        case .narrow: 24
        }
    }

    var body: some View {
        HStack(spacing: buttonSpacing) {
            if showsChapterButtons {
                Button {
                    player.previousChapter()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title3)
                        .frame(width: chapterButtonSize, height: chapterButtonSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(.audiobookTransportPreviousChapter))
            }

            Button {
                player.skipBackward()
            } label: {
                Image(systemName: SeekIntervalLabel.symbolName(.backward, seconds: player.skipIntervals.backward))
                    .font(density == .regular ? .title : .title2)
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
                        .font(.system(size: playIconSize, weight: .heavy))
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
                    .font(density == .regular ? .title : .title2)
                    .frame(width: skipButtonSize, height: skipButtonSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(SeekIntervalLabel.accessibilityLabel(.forward, seconds: player.skipIntervals.forward))

            if showsChapterButtons {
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
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloOnSurface)
    }
}
#endif
