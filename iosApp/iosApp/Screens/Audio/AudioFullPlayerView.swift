import Combine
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
        /// Only the tabletop deck hosts playback in the tab strip.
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
        if selected == .playback { return hasChapters ? .chapters : .sleep }
        return selected == .chapters && !hasChapters ? .sleep : selected
    }

    static func availableTabletopDeckTabs(hasChapters: Bool) -> [InspectorTab] {
        hasChapters ? [.playback, .chapters, .sleep, .speed] : [.playback, .sleep, .speed]
    }

    static func resolvedTabletopDeckTab(_ selected: InspectorTab, hasChapters: Bool) -> InspectorTab {
        selected == .chapters && !hasChapters ? .playback : selected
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
        if let stop = player.directStop, !player.isLoading {
            if audioStore.canRetryDirectStop(stop) {
                directStopView(stop)
                    .background(AudioPlayerBackground(palette: player.palette, isPlaying: false))
                    // A profile switch can keep the same book in the player.
                    // The profile mirror itself isn't observable by SwiftUI.
                    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                        .receive(on: RunLoop.main)) { _ in
                        if player.directStop === stop, !player.canRecover(stop) {
                            audioStore.dismissFullPlayer()
                        }
                    }
            } else {
                ErrorView(state: ErrorState(HTTPError.authorityChanged), onGoBack: minimize)
                    .background(AudioPlayerBackground(palette: .fallback, isPlaying: false))
                    #if os(tvOS)
                    .onExitCommand { minimize() }
                    #endif
            }
        } else {
            playerView(player)
        }
    }

    private func directStopView(_ stop: AudioPlayerViewModel.DirectStop) -> some View {
        let changesPath = audioStore.isSwitchingToAutomatic || DirectConnections.shared.connectionPath == .directOnly
        let retryTitle: LocalizedStringResource = changesPath ? .playerErrorSwitchToAutomatic : .shellErrorViewTryAgain
        let message = audioStore.player.error?.message ?? DirectOnlyUnavailable().localizedDescription
        let retry: () -> Void = { audioStore.retryDirectStop(stop, switchToAutomatic: changesPath) }
        #if os(tvOS)
        return TVPlayerErrorCard(
            message: message,
            retryTitle: AppLanguage.string(retryTitle, locale: locale),
            retryChangesASetting: changesPath,
            onRetry: retry,
            onGoBack: minimize
        )
        .id(changesPath)
        .onExitCommand { minimize() }
        #else
        return ContentUnavailableView {
            Label(.playerErrorCantPlayTitle, systemImage: "exclamationmark.triangle.fill")
        } description: {
            Text(verbatim: message)
        } actions: {
            Button(retryTitle, action: retry)
                .siloPrimaryButton()
                .disabled(audioStore.isSwitchingToAutomatic)
            Button(.playerGoBack, action: minimize)
                .buttonStyle(.plain)
        }
        #endif
    }

    private func playerView(_ player: AudioPlayerViewModel) -> some View {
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
        // tvOS has no mini player, so a book left playing behind the app
        // would have nothing on screen to show or stop it. Back ends it.
        .onExitCommand(perform: stopAndDismiss)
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

    #if os(tvOS)
    /// Leaves at once and saves the position behind the dismissal. Closing
    /// through the store also cancels a start that is still loading.
    private func stopAndDismiss() {
        minimize()
        Task { await audioStore.close() }
    }
    #endif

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
                    portraitLayout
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
            case .foldedStatusColumn, .portrait:
                portraitLayout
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

    private var portraitLayout: some View {
        PortraitPlayerLayout(
            player: player,
            isPreparing: player.isLoading,
            statusColumn: currentMode == .foldedStatusColumn ? statusColumn : nil,
            onShowChapters: onShowChapters,
            onMinimize: onMinimize,
            onStop: onStop
        )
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
