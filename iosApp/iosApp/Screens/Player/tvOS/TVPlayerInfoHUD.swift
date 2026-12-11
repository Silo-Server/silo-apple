#if os(tvOS)
import SwiftUI

/// Infuse-style floating top-center HUD. A pill-tab header (Info / Video /
/// Audio / Subtitles / Chapters) selects which content pane renders below.
/// Drops on top of the video with no dimming backdrop so playback stays
/// visible, matching the "HUD over media" idiom rather than a modal sheet.
/// Menu dismisses via `onExitCommand` on the host view.
///
/// Focus model (see docs/tvos-focus.md): every interactive row is a real
/// `Button` and movement is owned entirely by the tvOS focus engine —
/// columns are `.focusSection()`s and the tab bar routes entry to the
/// active pill with `defaultFocus(priority: .userInitiated)`. `@FocusState`
/// is used only to seed focus (HUD open, dialog open) and to restore it
/// (dialog close), never to drive per-press movement. The two read-only
/// panes (Info / Stats) are single composite focusables that page their
/// scroll content, which is the sanctioned exception.
struct TVPlayerInfoHUD: View {
    let viewModel: PlayerViewModel
    @Binding var activeTab: Tab
    @State private var readOnlyPaneIsAtTop = true
    @State private var subtitleOverlayActive = false
    @State private var showSubtitleSearchMenu = false
    @State private var showAITranslateMenu = false

    private var subtitleMenuPresented: Bool {
        showSubtitleSearchMenu || showAITranslateMenu
    }
    /// Focus target for the tab-bar pills, owned by `TVPlayerControls`.
    /// Sharing this via `@FocusState.Binding` lets the parent seed focus on
    /// a specific pill when the HUD opens, which is critical: without a
    /// deterministic initial focus the Menu button has nothing to bubble
    /// `onExitCommand` from and the user can get stuck.
    @FocusState.Binding var focusedTab: Tab?
    let onDismiss: () -> Void

    enum Tab: Hashable, CaseIterable {
        case info, stats, video, audio, subtitles, chapters

        var title: LocalizedStringResource {
            switch self {
            case .info:      return .optionsTabInfo
            case .stats:     return .optionsTabStats
            case .video:     return .optionsTabVideo
            case .audio:     return .optionsTabAudio
            case .subtitles: return .optionsTabSubtitles
            case .chapters:  return .optionsTabChapters
            }
        }
    }

    /// Tabs shown for the current session. Info, Stats and Video are always
    /// available; Audio / Subtitles / Chapters are hidden (not disabled) when
    /// the stream has none of those.
    ///
    /// Subtitles also appears when the stream has no tracks but the server can
    /// still produce them (AI transcription or translation, or a provider
    /// search), because the tab is the only entry point to those actions. The
    /// search term uses the *enabled* predicate, not the visible one, so a
    /// greyed-out row is never the sole reason the tab exists.
    private var availableTabs: [Tab] {
        var tabs: [Tab] = [.info, .stats, .video]
        if !viewModel.audioTracks.isEmpty { tabs.append(.audio) }
        if !viewModel.subtitleTracks.isEmpty
            || SubtitleTranslateMenu.hasActionableSource(viewModel)
            || viewModel.subtitleSearchEnabled {
            tabs.append(.subtitles)
        }
        if !viewModel.chapters.isEmpty { tabs.append(.chapters) }
        return tabs
    }

    var body: some View {
        VStack(spacing: 14) {
            tabBar
                .padding(.top, 32)
            panel
                .padding(.horizontal, 200)
            Spacer(minLength: 0)
        }
        .onAppear {
            repairActiveTabIfUnavailable()
            // If the parent didn't seed focus (edge case on re-present), at
            // least make sure focus lands on the active tab so Menu has a
            // handler to bubble to.
            if focusedTab == nil {
                focusedTab = activeTab
            }
        }
        // Re-check on change: the provider probe can remove the Subtitles tab
        // mid-session; if it was active, move to the first available tab so
        // focus always has a target.
        .onChange(of: availableTabs) { _, _ in
            repairActiveTabIfUnavailable()
        }
        .onChange(of: activeTab) { _, _ in
            readOnlyPaneIsAtTop = true
        }
        .onExitCommand(perform: onDismiss)
        .disabled(subtitleMenuPresented)
        // Keep the HUD mounted for focus restoration, but show only the
        // search dialog over a backdrop that spans the whole player.
        .opacity(subtitleMenuPresented ? 0 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if showAITranslateMenu {
                SubtitleTranslateMenu(
                    viewModel: viewModel,
                    onDismiss: { showAITranslateMenu = false },
                    onJobStarted: {
                        showAITranslateMenu = false
                        onDismiss()
                    }
                )
            } else if showSubtitleSearchMenu {
                SubtitleSearchMenu(
                    viewModel: viewModel,
                    onDismiss: { showSubtitleSearchMenu = false },
                    onDownloaded: {
                        showSubtitleSearchMenu = false
                        onDismiss()
                    }
                )
            }
        }
    }

    // MARK: - Tab bar

    private var tabBar: some View {
        HStack(spacing: 12) {
            ForEach(availableTabs, id: \.self) { tab in
                TabPill(
                    title: tab.title,
                    isSelected: activeTab == tab,
                    focusedTab: $focusedTab,
                    tab: tab,
                    onSelect: { activeTab = tab }
                )
            }
        }
        .focusSection()
        // Info and Stats are single composite focus owners. Once either has
        // paged below its top anchor, remove the rail from the focus graph so
        // an Up press cannot both page the pane and escape to the active tab.
        // The pane re-enables the rail when it reaches the top again.
        .disabled(isReadOnlyPaneScrolled || subtitleOverlayActive)
        // Rail: moving Up from the panel must land on the *active* pill, not
        // the geometrically nearest one — with focus-driven selection a
        // nearest-pill landing would switch panes as a side effect.
        .defaultFocus($focusedTab, activeTab, priority: .userInitiated)
    }

    // MARK: - Panel

    private var panel: some View {
        Group {
            switch activeTab {
            case .info:
                InfoPane(
                    viewModel: viewModel,
                    isAtTop: $readOnlyPaneIsAtTop,
                    onMoveToTabs: focusActiveTab
                )
            case .stats:
                StatsPane(
                    viewModel: viewModel,
                    isAtTop: $readOnlyPaneIsAtTop,
                    onMoveToTabs: focusActiveTab
                )
            case .video:     VideoPane(viewModel: viewModel)
            case .audio:     AudioPane(viewModel: viewModel)
            case .subtitles:
                SubtitlesPane(
                    viewModel: viewModel,
                    overlayActive: $subtitleOverlayActive,
                    showSubtitleSearchMenu: $showSubtitleSearchMenu,
                    showAITranslateMenu: $showAITranslateMenu
                )
            case .chapters:  ChaptersPane(viewModel: viewModel, onSelect: onDismiss)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        // Width sits at ~60% of a 1920pt tvOS frame. Height is fixed at the
        // tallest pane's needs — content-hugging here would resize the panel
        // on every tab swap, which cascades into a SwiftUI relayout pass.
        // Top-aligned so short panes (Video with few rows) keep their column
        // headers pinned to the top instead of floating mid-panel.
        .frame(maxWidth: 1100, minHeight: 380, maxHeight: 380, alignment: .top)
        // Glass carries enough light that the panel lifts off the video
        // without extra dark tint; the stroke + shadow still define the
        // edge over a fully-black frame. Low-power TVs draw a flat
        // translucent fill instead (see siloPlayerGlass).
        .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
        .focusSection()
    }

    private var isReadOnlyPaneScrolled: Bool {
        (activeTab == .info || activeTab == .stats) && !readOnlyPaneIsAtTop
    }

    /// Move off a tab that is no longer in `availableTabs`, taking focus with
    /// it. Run on appear (a remembered `activeHUDTab` may not apply to this
    /// stream) and whenever the tab set changes underneath us.
    ///
    /// Focus is reseeded, not just the selection: whatever owned focus — the
    /// vanished pill, or a row inside the pane it selected — is leaving the
    /// hierarchy in this same update, and a tvOS view with no reachable focus
    /// target also has nothing for Menu to bubble `onExitCommand` from, which
    /// strands the user in the HUD. `.defaultFocus` only seeds on first
    /// appearance of the focus scope, so it cannot cover this.
    ///
    /// `availableTabs` always contains `.info`, so `first` is effectively
    /// non-nil; it stays optional to keep this honest if that ever changes.
    private func repairActiveTabIfUnavailable() {
        guard !availableTabs.contains(activeTab),
              let first = availableTabs.first else { return }
        activeTab = first
        focusedTab = first
    }

    /// Used by the composite Info/Stats panes when Up is pressed at the top
    /// of their scroll content. Button-based panes don't need this — the
    /// tab bar's `defaultFocus` rail routes native Up movement instead.
    private func focusActiveTab() {
        guard availableTabs.contains(activeTab) else {
            focusedTab = availableTabs.first
            return
        }
        focusedTab = activeTab
    }
}

// MARK: - Tab pill

private struct TabPill: View {
    let title: LocalizedStringResource
    let isSelected: Bool
    @FocusState.Binding var focusedTab: TVPlayerInfoHUD.Tab?
    let tab: TVPlayerInfoHUD.Tab
    let onSelect: () -> Void

    private var isFocused: Bool { focusedTab == tab }

    var body: some View {
        Button(action: onSelect) {
            Text(title)
        }
        .buttonStyle(HUDTabPillStyle(isSelected: isSelected))
        .focused($focusedTab, equals: tab)
        // Focus-driven selection: moving the remote across tabs swaps
        // the pane below without requiring a Select press. Matches the
        // native Apple TV segmented-control idiom.
        .onChange(of: isFocused) { _, focused in
            if focused { onSelect() }
        }
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct HUDTabPillStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        HUDTabPillBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct HUDTabPillBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(Capsule(style: .continuous).fill(background))
            .overlay(Capsule(style: .continuous).stroke(strokeColor, lineWidth: 1))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isSelected)
    }

    private var foreground: Color {
        (isSelected || isFocused) ? .black : .white
    }

    private var background: Color {
        if isSelected { return .white }
        if isFocused  { return .white.opacity(0.9) }
        return .black.opacity(0.45)
    }

    private var strokeColor: Color {
        (isSelected || isFocused) ? .clear : .white.opacity(0.18)
    }
}

// MARK: - Shared column header

private struct PaneColumn<Content: View>: View {
    let header: LocalizedStringResource
    let content: () -> Content

    init(_ header: LocalizedStringResource, @ViewBuilder content: @escaping () -> Content) {
        self.header = header
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(header)
                .font(.system(size: 14, weight: .semibold))
                .tracking(1.6)
                .foregroundStyle(.white.opacity(0.5))
                .textCase(.uppercase)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HUDScrollablePane<Content: View>: View {
    let accessibilityLabel: LocalizedStringResource
    let scrollTargetIDs: [String]
    @Binding var isAtTop: Bool
    let onMoveToTabs: () -> Void
    let content: () -> Content

    @State private var scrollTargetIndex: Int = 0
    @FocusState private var isFocused: Bool

    init(
        accessibilityLabel: LocalizedStringResource,
        scrollTargetIDs: [String] = [],
        isAtTop: Binding<Bool>,
        onMoveToTabs: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.accessibilityLabel = accessibilityLabel
        self.scrollTargetIDs = scrollTargetIDs
        self._isAtTop = isAtTop
        self.onMoveToTabs = onMoveToTabs
        self.content = content
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                content()
                    .padding(.trailing, 8)
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .focusable(true)
            .focused($isFocused)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(isFocused ? Color.white.opacity(0.86) : Color.clear, lineWidth: 2)
                    .padding(-10)
            )
            .scaleEffect(isFocused ? 1.01 : 1)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .accessibilityLabel(Text(accessibilityLabel))
            .onMoveCommand { direction in
                handleMove(direction, proxy: proxy)
            }
            .onChange(of: scrollTargetIDs) { _, targets in
                scrollTargetIndex = min(scrollTargetIndex, max(targets.count - 1, 0))
            }
            .onChange(of: scrollTargetIndex) { _, index in
                isAtTop = index == 0
            }
            .onAppear {
                isAtTop = scrollTargetIndex == 0
            }
            .onDisappear {
                isAtTop = true
            }
        }
    }

    private func handleMove(_ direction: MoveCommandDirection, proxy: ScrollViewProxy) {
        guard isFocused else { return }

        let nextIndex: Int
        switch direction {
        case .up:
            guard !scrollTargetIDs.isEmpty, scrollTargetIndex > 0 else {
                onMoveToTabs()
                return
            }
            nextIndex = max(scrollTargetIndex - 1, 0)
        case .down:
            guard !scrollTargetIDs.isEmpty else { return }
            nextIndex = min(scrollTargetIndex + 1, scrollTargetIDs.count - 1)
        default:
            return
        }

        guard nextIndex != scrollTargetIndex else { return }
        scrollTargetIndex = nextIndex

        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            proxy.scrollTo(scrollTargetIDs[nextIndex], anchor: .top)
        }
    }
}

/// Right-aligned "label — value" row used in the Info and options columns.
private struct LabelValueRow: View {
    let label: LocalizedStringResource
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white)
            Spacer(minLength: 16)
            Text(value)
                .font(.system(size: 22))
                .foregroundStyle(.white.opacity(0.7))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Row chrome

/// Shared row chrome for every interactive HUD row: white fill when focused,
/// optional faint wash when it represents the current selection. Owns all
/// focus appearance via `@Environment(\.isFocused)` and suppresses the system
/// halo — same idiom as `TVPillButtonStyle`.
private struct HUDRowButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = 10
    var isSelected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        HUDRowButtonBody(
            configuration: configuration,
            cornerRadius: cornerRadius,
            isSelected: isSelected
        )
    }
}

private struct HUDRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let cornerRadius: CGFloat
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(background)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var background: Color {
        if isFocused { return .white }
        if isSelected { return .white.opacity(0.14) }
        return .clear
    }
}

/// Chevron row that opens a picker dialog. Label/value colors invert when
/// the row is focused; movement and Select handling are native.
private struct HUDSettingRow: View {
    let label: LocalizedStringResource
    let value: String
    /// Optional secondary line under the label. Used to explain a disabled
    /// row — the trailing `value` slot is only ~165pt wide at 22pt semibold,
    /// which truncates any real sentence.
    var detail: String? = nil
    var colorHex: String? = nil
    var systemImage: String? = nil
    /// Off for rows that act in place rather than open a picker or menu.
    var showsChevron = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDSettingRowLabel(
                label: label,
                value: value,
                detail: detail,
                colorHex: colorHex,
                systemImage: systemImage,
                showsChevron: showsChevron
            )
        }
        .buttonStyle(HUDRowButtonStyle())
        .accessibilityLabel(Text(label))
        .accessibilityValue(value)
    }
}

/// Boolean row that flips on Select — one press instead of the previous
/// open-dialog → pick → close round-trip.
private struct HUDToggleRow: View {
    let label: LocalizedStringResource
    let isOn: Bool
    let onToggle: (Bool) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Button { onToggle(!isOn) } label: {
            HUDSettingRowLabel(
                label: label,
                value: AppLanguage.string(HUDPickerOptions.boolLabel(isOn), locale: locale),
                showsChevron: false
            )
        }
        .buttonStyle(HUDRowButtonStyle())
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(HUDPickerOptions.boolLabel(isOn)))
        .accessibilityAddTraits(.isToggle)
    }
}

private struct HUDSettingRowLabel: View {
    let label: LocalizedStringResource
    let value: String
    var detail: String? = nil
    var colorHex: String? = nil
    var systemImage: String? = nil
    let showsChevron: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 14) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 20, weight: .semibold))
            }
            // Second line mirrors `HUDTrackRowLabel`'s attributes line: 17pt,
            // dimmed, focus-inverted. Only rendered when a `detail` is given,
            // so ordinary rows keep their exact single-line metrics.
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.system(size: 22, weight: .medium))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 17))
                        .foregroundStyle(isFocused ? .black.opacity(0.62) : .white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 18)
            HStack(spacing: 10) {
                if let colorHex {
                    ColorSwatch(hex: colorHex)
                }
                Text(value)
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(isFocused ? .black.opacity(0.78) : .white.opacity(0.72))
                if showsChevron {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(isFocused ? .black.opacity(0.55) : .white.opacity(0.45))
                }
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

// MARK: - Info pane

private struct InfoPane: View {
    let viewModel: PlayerViewModel
    @Binding var isAtTop: Bool
    let onMoveToTabs: () -> Void

    @Environment(\.locale) private var locale

    private static let topAnchor = "info.top"
    private static let bottomAnchor = "info.bottom"

    var body: some View {
        HUDScrollablePane(
            accessibilityLabel: .playerHudInfoDetails,
            // Top/bottom anchors so Down can page a long overview to its end
            // and Up returns to the top, then to the tabs. Without any targets
            // the pane was a dead focus stop that couldn't scroll at all.
            scrollTargetIDs: [Self.topAnchor, Self.bottomAnchor],
            isAtTop: $isAtTop,
            onMoveToTabs: onMoveToTabs
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topAnchor)
                HStack(alignment: .top, spacing: 48) {
                PaneColumn(.playerHudTitle) {
                    if let series = viewModel.metadata.seriesTitle, !series.isEmpty {
                        Text(series.uppercased())
                            .font(.system(size: 16, weight: .semibold))
                            .tracking(1.8)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Text(displayTitle)
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let episode = viewModel.metadata.episodeTag {
                        Text(episode)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    if !metaBits.isEmpty {
                        Text(metaBits.joined(separator: "  ·  "))
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.65))
                            .monospacedDigit()
                    }
                    if let overview = viewModel.metadata.overview, !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: 20))
                            .foregroundStyle(.white.opacity(0.75))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 4)
                    }
                }

                // What is reaching the screen, in a row each. The exact
                // figures are the Stats tab's.
                PaneColumn(.playerHudNowPlayingHeading) {
                    InfoNowPlayingRows(viewModel: viewModel)
                    InfoCurrentChapterRow(viewModel: viewModel)
                }
                }
                Color.clear.frame(height: 0).id(Self.bottomAnchor)
            }
        }
    }

    private var displayTitle: String {
        viewModel.metadata.primaryTitle.isEmpty
            ? viewModel.title
            : viewModel.metadata.primaryTitle
    }

    private var metaBits: [String] {
        var bits: [String] = []
        if let year = viewModel.metadata.year { bits.append(LocaleFormat.integer(year, locale: locale)) }
        if viewModel.duration > 0 {
            bits.append(PlayerTimeFormatter.formatRuntime(viewModel.duration))
        }
        return bits
    }
}

/// The Info pane's "what am I watching" rows: picture, sound, subtitles and
/// how the file reaches the TV. Reads the stats in its own body, so their
/// once-a-second refresh re-renders these rows and not the whole pane.
private struct InfoNowPlayingRows: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        let stats = viewModel.playbackStats
        if let video = stats.video.summary {
            LabelValueRow(label: .playerHudVideo, value: video)
        }
        if let audio = audioValue {
            LabelValueRow(label: .playerHudAudio, value: audio)
        }
        LabelValueRow(label: .playerHudSubtitles, value: subtitleValue)
        if let playMethod = stats.playMethod {
            LabelValueRow(label: .playerHudPlayback, value: playMethod)
        }
    }

    /// The selected track as the Audio tab names it, with its format:
    /// "English · EAC3 5.1".
    private var audioValue: String? {
        guard let track = viewModel.audioTracks.first(where: { $0.trackId == viewModel.selectedAudioId }) else {
            return nil
        }
        let format = [TrackLabels.audioCodec(track.codec), track.channelCountLabel]
            .compactMap { $0 }
            .joined(separator: " ")
        return format.isEmpty ? track.primaryLabel : "\(track.primaryLabel) · \(format)"
    }

    private var subtitleValue: String {
        viewModel.subtitleTracks.first(where: { $0.trackId == viewModel.selectedSubtitleId })?.singleLineLabel
            ?? AppLanguage.string(.playerTracksSubtitlesOff, locale: locale)
    }
}

/// Reads `currentTime` in its own body so the rest of the Info pane doesn't
/// re-render on every playback clock tick.
private struct InfoCurrentChapterRow: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    var body: some View {
        if let chapter = currentChapterTitle {
            LabelValueRow(label: .playerHudChapter, value: chapter)
        }
    }

    private var currentChapterTitle: String? {
        guard !viewModel.chapters.isEmpty,
              let current = viewModel.chapters.last(where: { $0.time <= viewModel.currentTime })
        else { return nil }
        return current.title ?? AppLanguage.string(.optionsChapterNumbered(LocaleFormat.integer(current.index + 1, locale: locale)), locale: locale)
    }
}

// MARK: - Stats pane

private struct StatsPane: View {
    let viewModel: PlayerViewModel
    @Binding var isAtTop: Bool
    let onMoveToTabs: () -> Void

    private static let topAnchor = "stats.top"
    private static let bottomAnchor = "stats.bottom"

    var body: some View {
        HUDScrollablePane(
            accessibilityLabel: .playerStatsTitle,
            scrollTargetIDs: scrollTargetIDs,
            isAtTop: $isAtTop,
            onMoveToTabs: onMoveToTabs
        ) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topAnchor)
                PlaybackStatsPanel(
                    stats: viewModel.playbackStats,
                    usesTVTypography: true,
                    usesTwoColumnLayout: true
                )
                Color.clear.frame(height: 0).id(Self.bottomAnchor)
            }
        }
    }

    /// Paging targets. The pane opens scrolled to the top (Playback beside
    /// Stream), so the target list must start with a top anchor — without
    /// it the index nominally sits on the first section while the view
    /// shows the top, making the first Down skip a section and, worse, Up
    /// exit to the tab bar while Playback and Stream are still scrolled off
    /// above. The bottom anchor makes the tail of the last section
    /// reachable when it is taller than the viewport.
    private var scrollTargetIDs: [String] {
        var ids: [String] = [Self.topAnchor]
        if !viewModel.playbackStats.engineRows.isEmpty {
            ids.append(PlaybackStatsPanel.engineSectionID)
        }
        ids.append(Self.bottomAnchor)
        return ids
    }
}

// MARK: - Video pane

/// Picture and playback controls: what the video looks like on the left, how
/// it plays on the right. Multi-option settings open the shared picker
/// dialog; booleans toggle in place. Focus movement between rows and across
/// the two columns is native. Subtitle timing lives in the Subtitles pane.
private struct VideoPane: View {
    let viewModel: PlayerViewModel

    @Environment(\.locale) private var locale

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    /// Identity for the picker-backed rows, used only to restore focus after
    /// the dialog closes.
    private enum Field: Hashable {
        case quality
        case speed
        case aspect
        case sleepTimer
    }

    var body: some View {
        ZStack {
            HStack(alignment: .top, spacing: 48) {
                PaneColumn(.playerHudPicture) {
                    VStack(spacing: 2) {
                        if viewModel.hasQualityChoice {
                            HUDSettingRow(label: .optionsQuality, value: qualityValue) {
                                // The row stays focusable (disabling a focused
                                // row would move focus); it reads "Switching..."
                                // and opens nothing until the switch lands.
                                guard !viewModel.isQualitySwitching else { return }
                                presentPicker(
                                    for: .quality,
                                    HUDPickerPresentation(
                                        title: .optionsQuality,
                                        options: qualityOptions,
                                        // No row is checked while a fixed saved
                                        // resolution sets the quality.
                                        selection: viewModel.highlightedQualityOptionId ?? "",
                                        onSelect: { viewModel.switchQuality($0) }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .quality)
                        }

                        HUDSettingRow(label: .playerHudAspect, value: viewModel.settings.videoGravity.label) {
                            presentPicker(
                                for: .aspect,
                                HUDPickerPresentation(
                                    title: .playerHudAspect,
                                    options: Self.aspectOptions,
                                    selection: viewModel.settings.videoGravity.rawValue,
                                    onSelect: { value in
                                        if let gravity = VideoGravity(rawValue: value) {
                                            viewModel.setVideoGravity(gravity)
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .aspect)
                    }
                }
                .focusSection()

                PaneColumn(.playerHudPlayback) {
                    VStack(spacing: 2) {
                        // A Watch Party sets the speed and what plays next
                        // for the room. The sleep timer stays: it is this
                        // viewer's own, and at zero it leaves the party.
                        if !viewModel.isWatchPartyPlayback {
                            HUDSettingRow(label: .playerSettingsSpeed, value: Self.speedLabel(viewModel.settings.playbackSpeed)) {
                                presentPicker(
                                    for: .speed,
                                    HUDPickerPresentation(
                                        title: .playerHudPickerPlaybackSpeed,
                                        options: Self.speedOptions,
                                        selection: speedID(viewModel.settings.playbackSpeed),
                                        onSelect: { value in
                                            if let speed = Double(value) {
                                                viewModel.setPlaybackSpeed(speed)
                                            }
                                        }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .speed)

                            HUDToggleRow(label: .optionsAutoplayNext, isOn: viewModel.settings.autoPlayNextEpisode) {
                                viewModel.settings.setAutoPlayNextEpisode($0)
                            }
                        }

                        SleepTimerRow(timer: viewModel.sleepTimer) {
                            presentPicker(
                                for: .sleepTimer,
                                HUDPickerPresentation(
                                    title: .playerSleepTimerPickerTitle,
                                    options: sleepTimerOptions,
                                    selection: String(viewModel.sleepTimer.selectedDurationOption),
                                    onSelect: { value in
                                        // Off is 0, which cancels.
                                        if let minutes = Int(value) {
                                            viewModel.sleepTimer.start(minutes: minutes)
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .sleepTimer)
                    }
                }
                .focusSection()
            }
            .disabled(activePicker != nil)
            .opacity(activePicker != nil ? 0.28 : 1)

            if let activePicker {
                HUDPickerDialog(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    onSelect: activePicker.onSelect,
                    onClose: closePicker
                )
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
    }

    private var qualityValue: String {
        if viewModel.isQualitySwitching {
            return AppLanguage.string(.playerHudQualitySwitching, locale: locale)
        }
        if let error = viewModel.qualitySwitchError, !error.isEmpty {
            return error
        }
        // A local Settings rung's bitrate is not the session's, so the
        // fallback names the preference without one.
        return viewModel.activeQualityOption?.labelWithBitrate
            ?? ApplePlaybackQuality.displayName(for: viewModel.activeQualityId)
    }

    private var qualityOptions: [HUDDropdownOption] {
        viewModel.qualityOptions.map { .init(id: $0.id, label: $0.labelWithBitrate) }
    }

    /// Computed on each read, so the labels follow the app's language.
    private var sleepTimerOptions: [HUDDropdownOption] {
        SleepTimer.durationOptions.map { minutes in
            HUDDropdownOption(
                id: String(minutes),
                label: AppLanguage.string(SleepTimer.durationLabel(minutes: minutes), locale: locale)
            )
        }
    }

    private func presentPicker(for field: Field, _ presentation: HUDPickerPresentation) {
        pickerReturnField = field
        activePicker = presentation
    }

    private func closePicker() {
        let field = pickerReturnField
        activePicker = nil
        if let field {
            focusedField = field
        }
    }

    private func speedID(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// "1.0×", "1.25×", in the app's language ("1,25×").
    private static func speedLabel(_ value: Double) -> String {
        LocaleFormat.decimal(value, fractionDigits: value == 1.0 ? 1 : 2) + "×"
    }

    /// Computed on each read, so the labels follow the app's language. The
    /// ids stay "1.25" in every language.
    private static var speedOptions: [HUDDropdownOption] {
        [0.75, 1.0, 1.25, 1.5, 2.0].map { value in
            HUDDropdownOption(id: String(format: "%.2f", value), label: speedLabel(value))
        }
    }

    /// Computed on each read, so the labels follow the app's language.
    private static var aspectOptions: [HUDDropdownOption] {
        VideoGravity.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }
}

/// Reads the timer in its own body, so only this row redraws each second
/// while the countdown runs, not the whole pane.
private struct SleepTimerRow: View {
    let timer: SleepTimer
    let action: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        HUDSettingRow(
            label: .playerSleepTimerPickerTitle,
            value: value,
            systemImage: "moon.zzz.fill",
            action: action
        )
    }

    private var value: String {
        timer.isActive
            ? PlayerTimeFormatter.formatCountdown(timer.remainingSeconds, locale: locale)
            : AppLanguage.string(.playerSleepTimerOff, locale: locale)
    }
}

private struct HUDDropdownOption: Identifiable, Hashable {
    let id: String
    let label: String
    var colorHex: String? = nil
}

private enum HUDPickerOptions {
    // Computed on each read, so the labels follow the app's language.
    static var subtitleSizes: [HUDDropdownOption] {
        SubtitleFontSizePreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    static var subtitlePositions: [HUDDropdownOption] {
        SubtitlePositionPreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    static func boolLabel(_ value: Bool) -> LocalizedStringResource {
        value ? .optionsOn : .optionsOff
    }

    static func delayLabel(_ milliseconds: Int) -> String {
        if milliseconds == 0 { return LocaleFormat.integer(0) + " ms" }
        return (milliseconds > 0 ? "+" : "") + LocaleFormat.integer(milliseconds) + " ms"
    }

    static func delayOptions(
        from lowerBound: Int,
        through upperBound: Int,
        by step: Int,
        including currentValue: Int
    ) -> [HUDDropdownOption] {
        var values = Array(stride(from: lowerBound, through: upperBound, by: step))
        values.append(currentValue)
        return Set(values)
            .sorted()
            .map { .init(id: String($0), label: delayLabel($0)) }
    }
}

private struct HUDPickerPresentation: Identifiable {
    let id = UUID()
    let title: LocalizedStringResource
    let options: [HUDDropdownOption]
    let selection: String
    let onSelect: (String) -> Void
}

/// Modal option list over a dimmed, `.disabled` pane — disabling the
/// background is what keeps focus contained in here. Movement and
/// keep-visible scrolling are native; focus is seeded onto the current
/// selection when the dialog appears.
private struct HUDPickerDialog: View {
    let title: LocalizedStringResource
    let options: [HUDDropdownOption]
    let selection: String
    let onSelect: (String) -> Void
    let onClose: () -> Void

    @FocusState private var focusedOptionID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.white)

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: options.count > 7) {
                    VStack(spacing: 4) {
                        ForEach(options) { option in
                            HUDPickerOptionRow(
                                option: option,
                                isSelected: isSelected(option)
                            ) {
                                onSelect(option.id)
                                onClose()
                            }
                            .focused($focusedOptionID, equals: option.id)
                            .id(option.id)
                        }
                    }
                }
                .frame(maxHeight: 520)
                .onAppear {
                    if let initialFocusID {
                        proxy.scrollTo(initialFocusID, anchor: .center)
                        focusedOptionID = initialFocusID
                    }
                }
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 28)
        .frame(width: 620, alignment: .topLeading)
        .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.62), radius: 26, y: 14)
        .focusSection()
        .defaultFocus($focusedOptionID, initialFocusID)
        .onExitCommand(perform: onClose)
        .transition(.scale(scale: 0.96).combined(with: .opacity))
    }

    private func isSelected(_ option: HUDDropdownOption) -> Bool {
        option.id.caseInsensitiveCompare(selection) == .orderedSame
    }

    private var initialFocusID: String? {
        options.first(where: isSelected)?.id ?? options.first?.id
    }

}

private struct HUDPickerOptionRow: View {
    let option: HUDDropdownOption
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HUDPickerOptionLabel(option: option, isSelected: isSelected)
        }
        .buttonStyle(HUDRowButtonStyle(isSelected: isSelected))
        .accessibilityLabel(option.label)
        .accessibilityValue(isSelected ? Text(.playerMenuSelected) : Text(verbatim: ""))
    }
}

private struct HUDPickerOptionLabel: View {
    let option: HUDDropdownOption
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 14) {
            if let colorHex = option.colorHex {
                ColorSwatch(hex: colorHex)
            }
            Text(option.label)
                .font(.system(size: 24, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 12)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 22, weight: .semibold))
            }
        }
        .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

private struct ColorSwatch: View {
    let hex: String

    var body: some View {
        Circle()
            .fill(Color(hex: hex))
            .frame(width: 18, height: 18)
            .overlay(Circle().stroke(Color.white.opacity(0.45), lineWidth: 1))
    }
}

private struct SubtitleAppearanceDialog: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void

    @Environment(\.locale) private var locale

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case close
        case matchSystem
        case style
        case font
        case size
        case textColor
        case textOpacity
        case outlineToggle
        case outlineColor
        case backgroundColor
        case opacity
        case position
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.playerHudAppearanceEyebrow)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(.white.opacity(0.55))
                        Text(.playerHudStyleAndColors)
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    Spacer()
                    closeButton
                }

                ScrollView(showsIndicators: true) {
                    VStack(spacing: 2) {
                        HUDToggleRow(
                            label: .playerSubtitlesUseDeviceSettings,
                            isOn: viewModel.settings.subtitleMatchesSystemAppearance
                        ) { enabled in
                            viewModel.setSubtitleMatchesSystemAppearance(enabled)
                        }
                        .focused($focusedField, equals: .matchSystem)
                        .id(Field.matchSystem)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleBackgroundStyle,
                            value: viewModel.settings.subtitleAppearance.backgroundStyle.label
                        ) {
                            presentPicker(
                                for: .style,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleStyle,
                                    options: Self.backgroundStyleOptions,
                                    selection: viewModel.settings.subtitleAppearance.backgroundStyle.rawValue,
                                    onSelect: { value in
                                        if let style = SubtitleBackgroundStylePreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance {
                                                $0.backgroundStyle = style
                                                if style == .box && $0.backgroundOpacity == 0 {
                                                    $0.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                                                }
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .style)
                        .id(Field.style)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleFont,
                            value: viewModel.settings.subtitleAppearance.fontFamily.label
                        ) {
                            presentPicker(
                                for: .font,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleFont,
                                    options: Self.fontFamilyOptions,
                                    selection: viewModel.settings.subtitleAppearance.fontFamily.rawValue,
                                    onSelect: { value in
                                        if let font = SubtitleFontFamilyPreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.fontFamily = font }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .font)
                        .id(Field.font)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleSize,
                            value: viewModel.settings.subtitleAppearance.fontSize.label
                        ) {
                            presentPicker(
                                for: .size,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitleSize,
                                    options: HUDPickerOptions.subtitleSizes,
                                    selection: viewModel.settings.subtitleAppearance.fontSize.rawValue,
                                    onSelect: { value in
                                        if let size = SubtitleFontSizePreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.fontSize = size }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .size)
                        .id(Field.size)

                        HUDSettingRow(
                            label: .playerHudAppearanceText,
                            value: label(for: viewModel.settings.subtitleAppearance.fontColor, in: Self.fontColorOptions),
                            colorHex: viewModel.settings.subtitleAppearance.fontColor
                        ) {
                            presentPicker(
                                for: .textColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerTextColor,
                                    options: Self.fontColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.fontColor,
                                    onSelect: { value in
                                        viewModel.updateSubtitleAppearance { $0.fontColor = value }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .textColor)
                        .id(Field.textColor)

                        if viewModel.settings.offersSubtitleTextOpacity {
                            HUDSettingRow(label: .playerSubtitlesStyleTextOpacityLabel, value: textOpacityLabel) {
                                presentPicker(
                                    for: .textOpacity,
                                    HUDPickerPresentation(
                                        title: .playerSubtitlesStyleTextOpacityLabel,
                                        options: Self.opacityOptions(
                                            current: viewModel.settings.subtitleAppearance.textOpacity,
                                            lowest: 25
                                        ),
                                        selection: String(viewModel.settings.subtitleAppearance.textOpacity),
                                        onSelect: { value in
                                            if let opacity = Int(value) {
                                                viewModel.updateSubtitleAppearance { $0.textOpacity = opacity }
                                            }
                                        }
                                    )
                                )
                            }
                            .focused($focusedField, equals: .textOpacity)
                            .id(Field.textOpacity)
                        }

                        HUDToggleRow(
                            label: .playerSubtitlesStyleTextOutline,
                            isOn: viewModel.settings.subtitleAppearance.textOutline
                        ) { enabled in
                            viewModel.updateSubtitleAppearance { $0.textOutline = enabled }
                        }
                        .focused($focusedField, equals: .outlineToggle)
                        .id(Field.outlineToggle)

                        HUDSettingRow(
                            label: .playerHudSubtitleOutline,
                            value: viewModel.settings.subtitleAppearance.textOutline
                                ? label(for: viewModel.settings.subtitleAppearance.textOutlineColor, in: Self.outlineColorOptions)
                                : "—",
                            colorHex: viewModel.settings.subtitleAppearance.textOutline
                                ? viewModel.settings.subtitleAppearance.textOutlineColor
                                : nil
                        ) {
                            presentPicker(
                                for: .outlineColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerOutlineColor,
                                    options: Self.outlineColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.textOutlineColor,
                                    onSelect: { value in
                                        // Picking a color turns the outline on.
                                        viewModel.updateSubtitleAppearance {
                                            $0.textOutlineColor = value
                                            $0.textOutline = true
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .outlineColor)
                        .id(Field.outlineColor)

                        HUDSettingRow(
                            label: .playerSubtitlesStyleBackground,
                            value: viewModel.settings.subtitleAppearance.backgroundStyle == .box
                                ? label(for: viewModel.settings.subtitleAppearance.backgroundColor, in: Self.backgroundColorOptions)
                                : "—",
                            colorHex: viewModel.settings.subtitleAppearance.backgroundStyle == .box
                                ? viewModel.settings.subtitleAppearance.backgroundColor
                                : nil
                        ) {
                            presentPicker(
                                for: .backgroundColor,
                                HUDPickerPresentation(
                                    title: .playerHudPickerBackgroundColor,
                                    options: Self.backgroundColorOptions,
                                    selection: viewModel.settings.subtitleAppearance.backgroundColor,
                                    onSelect: { value in
                                        // Picking a color switches the style to Box.
                                        viewModel.updateSubtitleAppearance {
                                            $0.backgroundColor = value
                                            $0.backgroundStyle = .box
                                            if $0.backgroundOpacity == 0 {
                                                $0.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .backgroundColor)
                        .id(Field.backgroundColor)

                        HUDSettingRow(label: .playerSubtitlesStyleOpacity, value: opacityLabel) {
                            presentPicker(
                                for: .opacity,
                                HUDPickerPresentation(
                                    title: .playerSubtitlesStyleBackgroundOpacityLabel,
                                    options: Self.opacityOptions(
                                        current: viewModel.settings.subtitleAppearance.backgroundOpacity,
                                        lowest: 0
                                    ),
                                    selection: String(viewModel.settings.subtitleAppearance.backgroundOpacity),
                                    onSelect: { value in
                                        if let opacity = Int(value) {
                                            viewModel.updateSubtitleAppearance {
                                                $0.backgroundOpacity = opacity
                                                if opacity > 0 {
                                                    $0.backgroundStyle = .box
                                                }
                                            }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .opacity)
                        .id(Field.opacity)

                        HUDSettingRow(
                            label: .playerSubtitlesStylePosition,
                            value: viewModel.settings.subtitleAppearance.position.label
                        ) {
                            presentPicker(
                                for: .position,
                                HUDPickerPresentation(
                                    title: .playerHudPickerSubtitlePosition,
                                    options: HUDPickerOptions.subtitlePositions,
                                    selection: viewModel.settings.subtitleAppearance.position.rawValue,
                                    onSelect: { value in
                                        if let position = SubtitlePositionPreset(rawValue: value) {
                                            viewModel.updateSubtitleAppearance { $0.position = position }
                                        }
                                    }
                                )
                            )
                        }
                        .focused($focusedField, equals: .position)
                        .id(Field.position)
                    }
                    .padding(.trailing, 8)
                }
                .frame(maxHeight: 560)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .frame(width: 720, alignment: .topLeading)
            .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.6), radius: 26, y: 14)
            .focusSection()
            .defaultFocus($focusedField, .style)
            .disabled(activePicker != nil)
            .opacity(activePicker != nil ? 0.28 : 1)

            if let activePicker {
                HUDPickerDialog(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    onSelect: activePicker.onSelect,
                    onClose: closePicker
                )
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
        // Defensive: the picker's own exit handler consumes Menu while it has
        // focus, but if focus ever escapes it we still want Menu to close the
        // picker, not tear down the whole dialog.
        .onExitCommand(perform: activePicker == nil ? onClose : closePicker)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            HUDCloseButtonLabel()
        }
        .buttonStyle(HUDCircleButtonStyle())
        .focused($focusedField, equals: .close)
        .accessibilityLabel(Text(.playerHudCloseAppearance))
    }

    private func presentPicker(for field: Field, _ presentation: HUDPickerPresentation) {
        pickerReturnField = field
        activePicker = presentation
    }

    private func closePicker() {
        let field = pickerReturnField
        activePicker = nil
        if let field {
            focusedField = field
        }
    }

    private var opacityLabel: String {
        guard viewModel.settings.subtitleAppearance.backgroundStyle == .box,
              viewModel.settings.subtitleAppearance.backgroundOpacity > 0 else {
            return AppLanguage.string(.optionsOff, locale: locale)
        }
        return LocaleFormat.percent(viewModel.settings.subtitleAppearance.backgroundOpacity)
    }

    private var textOpacityLabel: String {
        LocaleFormat.percent(viewModel.settings.subtitleAppearance.textOpacity)
    }

    private func label(for id: String, in options: [HUDDropdownOption]) -> String {
        options.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }?.label ?? id
    }

    // The option lists are computed on each read, so their labels follow
    // the app's language.
    private static var backgroundStyleOptions: [HUDDropdownOption] {
        SubtitleBackgroundStylePreset.selectableCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    private static var fontFamilyOptions: [HUDDropdownOption] {
        SubtitleFontFamilyPreset.allCases.map { .init(id: $0.rawValue, label: $0.label) }
    }

    /// 25-point steps from `lowest`, plus the current value when another
    /// client stored one between them. Text opacity starts at 25 (the schema's
    /// floor is 1, which is invisible); background opacity starts at Off.
    private static func opacityOptions(current: Int, lowest: Int) -> [HUDDropdownOption] {
        SubtitleAppearance.opacityPickerValues(current: current, lowest: lowest, step: 25)
            .map { .init(id: String($0), label: $0 == 0 ? AppLanguage.string(.optionsOff) : LocaleFormat.percent($0)) }
    }

    private static var fontColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.fontColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }

    private static var outlineColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.outlineColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }

    private static var backgroundColorOptions: [HUDDropdownOption] {
        SubtitleAppearance.backgroundColors.map { .init(id: $0.hex, label: $0.label, colorHex: $0.hex) }
    }
}

private struct SubtitleBrightnessDialog: View {
    let viewModel: PlayerViewModel
    let onClose: () -> Void

    @Environment(\.locale) private var locale
    /// The playing range first, fixed for as long as the dialog is open: rows must not move under the
    /// focused one when the engine publishes a new range (docs/tvos-focus.md).
    @State private var orderedRanges: [SubtitleDynamicRange]

    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Field?
    @FocusState private var focusedField: Field?

    init(viewModel: PlayerViewModel, onClose: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onClose = onClose
        let active = viewModel.activeDynamicRange
        _orderedRanges = State(initialValue: [active] + SubtitleDynamicRange.allCases.filter { $0 != active })
    }

    private enum Field: Hashable {
        case close
        case deviceOverride
        case range(SubtitleDynamicRange)
    }

    private var matchesSystem: Bool {
        viewModel.settings.subtitleMatchesSystemAppearance
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(.playerSubtitlesBrightness)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(1.6)
                            .foregroundStyle(.white.opacity(0.55))
                            .textCase(.uppercase)
                        Text(.playerSubtitlesBrightnessActiveRange(
                            AppLanguage.string(viewModel.activeDynamicRange.shortLabelResource, locale: locale)
                        ))
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                    }
                    Spacer()
                    closeButton
                }

                ScrollView(showsIndicators: true) {
                    VStack(spacing: 2) {
                        ForEach(orderedRanges) { range in
                            let isActive = range == viewModel.activeDynamicRange
                            let rangeLabel = AppLanguage.string(range.shortLabelResource, locale: locale)
                            let title: LocalizedStringResource = isActive
                                ? .playerSubtitlesBrightnessActiveRange(rangeLabel)
                                : range.settingsLabelResource
                            HUDSettingRow(
                                label: title,
                                value: matchesSystem
                                    ? AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
                                    : LocaleFormat.percent(viewModel.settings.subtitleBrightness[range])
                            ) {
                                guard !matchesSystem else { return }
                                presentPicker(
                                    for: .range(range),
                                    HUDPickerPresentation(
                                        title: title,
                                        options: Self.brightnessOptions(current: viewModel.settings.subtitleBrightness[range]),
                                        selection: String(viewModel.settings.subtitleBrightness[range]),
                                        onSelect: { value in
                                            if let percent = Int(value) {
                                                viewModel.updateSubtitleBrightness { $0[range] = percent }
                                            }
                                        }
                                    )
                                )
                            }
                            .disabled(matchesSystem)
                            .opacity(matchesSystem ? 0.45 : 1)
                            .focused($focusedField, equals: .range(range))
                            .id(Field.range(range))
                        }

                        HUDToggleRow(
                            label: .playerHudOnlyOnThisAppleTv,
                            isOn: viewModel.settings.subtitleUsesDeviceBrightnessOverride
                        ) { enabled in
                            Task { await viewModel.setSubtitleBrightnessDeviceOverrideEnabled(enabled) }
                        }
                        .disabled(matchesSystem)
                        .opacity(matchesSystem ? 0.45 : 1)
                        .focused($focusedField, equals: .deviceOverride)
                        .id(Field.deviceOverride)

                        Text(matchesSystem
                             ? LocalizedStringResource.playerSubtitlesDeviceStyleNote
                             : .playerSubtitlesBrightnessNote)
                            .font(.system(size: 17))
                            .foregroundStyle(.white.opacity(0.55))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.top, 10)
                    }
                    .padding(.trailing, 8)
                }
                .frame(maxHeight: 500)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .frame(width: 720, alignment: .topLeading)
            .siloPlayerGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.6), radius: 26, y: 14)
            .focusSection()
            .defaultFocus($focusedField, matchesSystem ? .close : .range(orderedRanges[0]))
            .disabled(activePicker != nil)
            .opacity(activePicker != nil ? 0.28 : 1)

            if let activePicker {
                HUDPickerDialog(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    onSelect: activePicker.onSelect,
                    onClose: closePicker
                )
            }
        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
        .onExitCommand(perform: activePicker == nil ? onClose : closePicker)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            HUDCloseButtonLabel()
        }
        .buttonStyle(HUDCircleButtonStyle())
        .focused($focusedField, equals: .close)
        .accessibilityLabel(Text(.commonDone))
    }

    private func presentPicker(for field: Field, _ presentation: HUDPickerPresentation) {
        pickerReturnField = field
        activePicker = presentation
    }

    private func closePicker() {
        let field = pickerReturnField
        activePicker = nil
        if let field {
            focusedField = field
        }
    }

    private static func brightnessOptions(current: Int) -> [HUDDropdownOption] {
        SubtitleBrightness.pickerValues(current: current, step: 10)
            .map { .init(id: String($0), label: LocaleFormat.percent($0)) }
    }
}

private struct HUDCircleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HUDCircleButtonBody(configuration: configuration)
    }
}

private struct HUDCircleButtonBody: View {
    let configuration: ButtonStyleConfiguration

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(width: 46, height: 46)
            .background(Circle().fill(isFocused ? Color.white : Color.white.opacity(0.14)))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .focusEffectDisabled()
            .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
    }
}

private struct HUDCloseButtonLabel: View {
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Image(systemName: "xmark")
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(isFocused ? Color.black : Color.white)
    }
}

// MARK: - Audio pane

private struct AudioPane: View {
    let viewModel: PlayerViewModel

    var body: some View {
        HStack(alignment: .top, spacing: 48) {
            PaneColumn(.playerHudTracks) {
                ScrollView(showsIndicators: false) {
                    // Keep the complete focus graph mounted so native tvOS
                    // movement and keep-visible scrolling share one owner.
                    VStack(spacing: 2) {
                        ForEach(viewModel.audioTracks) { track in
                            HUDTrackRow(
                                name: track.primaryLabel,
                                attributes: track.attributesLabel,
                                isSelected: viewModel.selectedAudioId == track.trackId
                            ) {
                                viewModel.selectAudio(track)
                            }
                        }
                    }
                }
            }
            .focusSection()
        }
    }
}

// MARK: - Subtitles pane

private struct SubtitlesPane: View {
    let viewModel: PlayerViewModel
    @Binding var overlayActive: Bool
    @Binding var showSubtitleSearchMenu: Bool
    @Binding var showAITranslateMenu: Bool
    @State private var showAppearanceDialog = false
    @State private var showBrightnessDialog = false
    @State private var activePicker: HUDPickerPresentation?
    @State private var pickerReturnField: Option?
    @FocusState private var focusedOption: Option?
    @FocusState private var entryTrackFocused: Bool
    @Environment(\.locale) private var locale

    /// Identity for the options-column rows, used only to restore focus when
    /// a picker dialog, the appearance dialog, or the AI/search menu closes.
    private enum Option: Hashable {
        case translate
        case search
        case syncTiming
        case resetTiming
        case delay
        case save
        case appearance
        case brightness
    }

    private var hasPresentedOverlay: Bool {
        showAppearanceDialog || showBrightnessDialog || activePicker != nil || showAITranslateMenu
            || showSubtitleSearchMenu
    }

    var body: some View {
        ZStack {
            HStack(alignment: .top, spacing: 58) {
                PaneColumn(.playerHudTracks) { trackRows }
                    .frame(width: 470, alignment: .topLeading)
                    .focusSection()
                optionRows
                    .frame(width: 440, alignment: .topLeading)
                    .focusSection()
            }
            // The Subtitles pill is geometrically closest to the Options
            // column. Explicitly route Down into the leftmost Tracks column
            // so entering this pane is consistent with the other track panes.
            .defaultFocus($entryTrackFocused, true, priority: .userInitiated)
            .disabled(hasPresentedOverlay)
            .opacity(hasPresentedOverlay ? 0.28 : 1)

            if showAppearanceDialog {
                SubtitleAppearanceDialog(
                    viewModel: viewModel,
                    onClose: closeAppearanceDialog
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if showBrightnessDialog {
                SubtitleBrightnessDialog(
                    viewModel: viewModel,
                    onClose: closeBrightnessDialog
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
            }

            if let activePicker {
                HUDPickerDialog(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    onSelect: activePicker.onSelect,
                    onClose: closePicker
                )
            }

        }
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAppearanceDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showBrightnessDialog)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: activePicker?.id)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showAITranslateMenu)
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: showSubtitleSearchMenu)
        // The HUD rail selects panes on focus. Keep it out of the focus graph
        // while a dialog replaces its rows during search or other actions.
        .onChange(of: hasPresentedOverlay, initial: true) { _, presented in
            overlayActive = presented
        }
        .onDisappear { overlayActive = false }
        .onAppear { viewModel.refreshSubtitleSync() }
        // A refusal (403) swaps the Sync row for its unfocusable variant, and
        // a reset removes the Reset row; hand focus to a neighbour then.
        .onChange(of: timingFocusTargets) { _, targets in
            guard let focused = focusedOption, focused == .syncTiming || focused == .resetTiming,
                  !targets.contains(focused) else { return }
            if let neighbour = targets.first {
                focusedOption = neighbour
            } else if viewModel.backendCapabilities.supportsSubtitleDelay {
                focusedOption = .delay
            } else {
                entryTrackFocused = true
            }
        }
        .onChange(of: showSubtitleSearchMenu) { _, presented in
            if !presented {
                // Restore after the HUD becomes visible and focusable again.
                DispatchQueue.main.async {
                    guard !showSubtitleSearchMenu else { return }
                    restoreSubtitleSearchFocus()
                }
            }
        }
        .onChange(of: showAITranslateMenu) { _, presented in
            if !presented {
                DispatchQueue.main.async {
                    guard !showAITranslateMenu else { return }
                    if aiSubtitlesAvailable {
                        focusedOption = .translate
                    } else {
                        entryTrackFocused = true
                    }
                }
            }
        }
    }

    /// Restore focus to the "Search Subtitles…" row — unless the provider
    /// probe answered "unavailable" while the menu was open, which removes
    /// that row.
    /// Returning focus to an unreachable target would leave the pane with
    /// nothing focused, so fall back to the Tracks column's "Off" row, which
    /// is always present (docs/tvos-focus.md).
    private func restoreSubtitleSearchFocus() {
        if viewModel.subtitleSearchEnabled {
            focusedOption = .search
        } else {
            entryTrackFocused = true
        }
    }

    /// Whether the server's AI capabilities + the current track list offer any
    /// AI subtitle action (translate an existing text track, or transcribe
    /// audio). Gates the "Translate with AI…" row so it never opens an empty
    /// menu. Shared with the iOS `TrackSelectionSheet` via the same helper.
    private var aiSubtitlesAvailable: Bool {
        SubtitleTranslateMenu.hasActionableSource(viewModel)
    }

    private var appearanceSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let appearance = viewModel.settings.subtitleAppearance
        return [appearance.fontSize.label, appearance.backgroundStyle.label, appearance.position.label]
            .joined(separator: " · ")
    }

    private func presentPicker(for option: Option, _ presentation: HUDPickerPresentation) {
        pickerReturnField = option
        activePicker = presentation
    }

    private func closePicker() {
        let option = pickerReturnField
        activePicker = nil
        if let option {
            focusedOption = option
        }
    }

    private func closeAppearanceDialog() {
        showAppearanceDialog = false
        focusedOption = .appearance
    }

    private func closeBrightnessDialog() {
        showBrightnessDialog = false
        focusedOption = .brightness
    }

    private var brightnessSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let range = viewModel.activeDynamicRange
        let rangeLabel = AppLanguage.string(range.shortLabelResource, locale: locale)
        return "\(rangeLabel) · \(LocaleFormat.percent(viewModel.settings.subtitleBrightness[range]))"
    }

    private var showsSubtitleBrightness: Bool {
        viewModel.backendCapabilities.supportsSubtitleBrightness
            && viewModel.settings.offersSubtitleBrightness
    }

    @ViewBuilder
    private var trackRows: some View {
        ScrollView(showsIndicators: false) {
            // Eager by design: every native Button stays in one stable focus
            // graph, and the ScrollView performs its own keep-visible motion.
            VStack(alignment: .leading, spacing: 2) {
                HUDTrackRow(
                    name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
                    attributes: nil,
                    isSelected: viewModel.selectedSubtitleId == nil
                ) {
                    viewModel.disableSubtitles()
                }
                .focused($entryTrackFocused)
                ForEach(viewModel.orderedSubtitleTracks) { track in
                    HUDTrackRow(
                        name: track.primaryLabel,
                        attributes: attributes(for: track),
                        isSelected: viewModel.selectedSubtitleId == track.trackId,
                        isDisabled: track.hasUnsupportedFormat
                    ) {
                        viewModel.selectSubtitle(track)
                    }
                }

                if viewModel.supportsSecondarySubtitles,
                   viewModel.selectedSubtitleId != nil,
                   !viewModel.availableSecondarySubtitleTracks.isEmpty {
                    Text(.playerHudSecondaryHeading)
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(1.6)
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.top, 20)
                        .padding(.bottom, 4)
                        .padding(.leading, 14)
                    HUDTrackRow(
                        name: AppLanguage.string(.playerTracksSubtitlesOff, locale: locale),
                        attributes: nil,
                        isSelected: viewModel.selectedSecondarySubtitleId == nil
                    ) {
                        viewModel.disableSecondarySubtitles()
                    }
                    ForEach(viewModel.availableSecondarySubtitleTracks) { track in
                        HUDTrackRow(
                            name: track.primaryLabel,
                            attributes: track.attributesLabel,
                            isSelected: viewModel.selectedSecondarySubtitleId == track.trackId,
                            isDisabled: track.trackId == viewModel.selectedSubtitleId
                        ) {
                            viewModel.selectSecondarySubtitle(track)
                        }
                    }
                }
            }
        }
    }

    /// The track's attributes, followed by its sync status when it can be
    /// synced ("Syncing… 40%", "Synced −3.0 s").
    private func attributes(for track: PlayerTrack) -> String? {
        let status = track.hasUnsupportedFormat
            ? PlayerTrack.unsupportedFormatLabel
            : viewModel.subtitleSyncStatus(for: track)
        let parts = [track.attributesLabel, status].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The selected track's sync entry, when timing actions apply.
    private var selectedTiming: (key: String, entry: SubtitleSyncModel.Entry, canSync: Bool)? {
        let sync = viewModel.subtitleSync
        guard let key = viewModel.selectedSubtitleSyncKey, let entry = sync.entry(for: key),
              sync.showsTimingControls(entry) else { return nil }
        return (key, entry, sync.canSync(entry))
    }

    /// The timing rows that can hold focus right now.
    private var timingFocusTargets: [Option] {
        guard let timing = selectedTiming, !timing.entry.isForbidden else { return [] }
        var targets: [Option] = []
        if timing.canSync { targets.append(.syncTiming) }
        if timing.entry.canReset { targets.append(.resetTiming) }
        return targets
    }

    /// "Sync to Audio" and "Reset Timing" for the selected track, stored or a
    /// file next to the media, with a running sync's progress and the last
    /// result. Rows stay enabled while a request runs, so focus never lands
    /// on a row that just went inert; a press during a running job does
    /// nothing. The progress and the note under the rows never take focus.
    @ViewBuilder
    private var timingRows: some View {
        if let timing = selectedTiming {
            let entry = timing.entry
            let sync = viewModel.subtitleSync
            if entry.isForbidden {
                HUDSettingRow(
                    label: .playerTracksSyncToAudioButton,
                    value: "",
                    detail: sync.forbiddenMessage,
                    systemImage: "waveform",
                    showsChevron: false,
                    action: {}
                )
                .disabled(true)
                .opacity(0.35)
                .id(Option.syncTiming)
            } else {
                // An unsupported format keeps its explanation in the note
                // below, but no action that could never run.
                if timing.canSync {
                    HUDSettingRow(
                        label: entry.isInProgress ? .playerTracksSyncing : .playerTracksSyncToAudioButton,
                        value: "",
                        systemImage: "waveform",
                        showsChevron: false
                    ) {
                        guard !entry.isBusy, !entry.isInProgress else { return }
                        Task { await sync.requestSync(key: timing.key) }
                    }
                    .focused($focusedOption, equals: .syncTiming)
                    .id(Option.syncTiming)
                }
                if let job = entry.job, job.isInProgress {
                    VStack(alignment: .leading, spacing: 6) {
                        SubtitleSyncProgressBar(percent: SubtitleSyncLabel.percent(job) ?? 0)
                        if let phase = SubtitleSyncLabel.phase(job) {
                            Text(phase)
                                .font(.system(size: 17))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
                if entry.canReset {
                    HUDSettingRow(
                        label: .playerTracksResetTimingButton,
                        value: "",
                        systemImage: "arrow.uturn.backward",
                        showsChevron: false
                    ) {
                        guard !entry.isBusy, !entry.isInProgress else { return }
                        Task { await sync.resetTiming(key: timing.key) }
                    }
                    .focused($focusedOption, equals: .resetTiming)
                    .id(Option.resetTiming)
                }
                if let note = timingNote(entry, canSync: timing.canSync) {
                    Text(note.text)
                        .font(.system(size: 17))
                        .foregroundStyle(note.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                        .padding(.bottom, 10)
                }
            }
        }
    }

    /// The line under the timing rows: the last action's error, the last
    /// result, or what "Sync to Audio" does.
    private func timingNote(_ entry: SubtitleSyncModel.Entry, canSync: Bool) -> (text: String, color: Color)? {
        if let error = entry.error { return (error, Color(red: 1, green: 0.55, blue: 0.55)) }
        if let result = entry.result {
            return (result.text, result.isWarning ? Color.siloWarning.opacity(0.9) : .white.opacity(0.55))
        }
        if canSync, !entry.isInProgress { return (entry.actionNote, .white.opacity(0.45)) }
        return nil
    }

    /// The right-hand column, in three groups that each carry their own
    /// heading and appear only when they have a row: getting subtitles,
    /// their timing, and their style. One group per job keeps a row where a
    /// viewer looks for it, whichever capabilities the server offers.
    ///
    /// Scrollable: with every capability present the column outgrows the
    /// fixed panel height; without a ScrollView the last row clips at the
    /// panel edge and focus can't bring it fully into view.
    private var optionRows: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                if aiSubtitlesAvailable || viewModel.subtitleSearchEnabled {
                    PaneColumn(.playerHudOptions) {
                        VStack(spacing: 2) { sourceRows }
                    }
                }
                if viewModel.backendCapabilities.supportsSubtitleDelay || selectedTiming != nil {
                    PaneColumn(.playerTracksTiming) {
                        VStack(spacing: 2) {
                            delayRow
                            timingRows
                        }
                    }
                }
                if viewModel.backendCapabilities.supportsSubtitleStyling || showsSubtitleBrightness {
                    PaneColumn(.playerHudStyle) {
                        VStack(spacing: 2) { styleRows }
                    }
                }
            }
        }
    }

    /// Subtitles the file does not have: an AI track, or a provider search.
    @ViewBuilder
    private var sourceRows: some View {
        if aiSubtitlesAvailable {
            HUDSettingRow(
                label: .playerAiTranslateOpenMenu,
                value: "",
                systemImage: "sparkles"
            ) {
                showAITranslateMenu = true
            }
            .focused($focusedOption, equals: .translate)
            .id(Option.translate)
        }
        if viewModel.subtitleSearchEnabled {
            HUDSettingRow(
                label: .optionsSearchSubtitles,
                value: "",
                systemImage: "magnifyingglass"
            ) {
                showSubtitleSearchMenu = true
            }
            .focused($focusedOption, equals: .search)
            .id(Option.search)
        }
    }

    /// The manual delay, ahead of the automatic sync for the selected track.
    @ViewBuilder
    private var delayRow: some View {
        if viewModel.backendCapabilities.supportsSubtitleDelay {
            HUDSettingRow(label: .playerHudDelay, value: delayText) {
                presentPicker(
                    for: .delay,
                    HUDPickerPresentation(
                        title: .playerSettingsSubtitleDelayTitle,
                        options: HUDPickerOptions.delayOptions(
                            from: -2_000,
                            through: 2_000,
                            by: 100,
                            including: viewModel.settings.subtitleSyncMs
                        ),
                        selection: String(viewModel.settings.subtitleSyncMs),
                        onSelect: { value in
                            if let ms = Int(value) {
                                viewModel.setSubtitleSyncMilliseconds(ms)
                            }
                        }
                    )
                )
            }
            .focused($focusedOption, equals: .delay)
            .id(Option.delay)
        }
    }

    /// The appearance dialog holds every style setting, size and position
    /// included; its row names the current style. The switch under it says
    /// whether that style is this Apple TV's own.
    @ViewBuilder
    private var styleRows: some View {
        if viewModel.backendCapabilities.supportsSubtitleStyling {
            // The summary goes under the label: three settings do not fit the
            // trailing value slot.
            HUDSettingRow(
                label: .playerHudSubtitleAppearance,
                value: "",
                detail: appearanceSummary,
                systemImage: "textformat"
            ) {
                showAppearanceDialog = true
            }
            .focused($focusedOption, equals: .appearance)
            .id(Option.appearance)
            HUDToggleRow(
                label: .playerHudOnlyOnThisAppleTv,
                isOn: viewModel.settings.subtitleUsesDeviceAppearanceOverride
            ) { enabled in
                Task {
                    await viewModel.setSubtitleDeviceOverrideEnabled(enabled)
                }
            }
            .focused($focusedOption, equals: .save)
            .id(Option.save)
        }
        if showsSubtitleBrightness {
            HUDSettingRow(
                label: .playerSubtitlesBrightness,
                value: "",
                detail: brightnessSummary,
                systemImage: "sun.max"
            ) {
                showBrightnessDialog = true
            }
            .focused($focusedOption, equals: .brightness)
            .id(Option.brightness)
        }
    }

    private var delayText: String {
        HUDPickerOptions.delayLabel(viewModel.settings.subtitleSyncMs)
    }
}

// MARK: - Chapters pane

private struct ChaptersPane: View {
    let viewModel: PlayerViewModel
    let onSelect: () -> Void

    @Environment(\.locale) private var locale

    /// Updated by `CurrentChapterIndexReader` only when the chapter changes,
    /// so the list doesn't re-render on every playback clock tick.
    @State private var currentIndex: Int?

    var body: some View {
        PaneColumn(.optionsChapters) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                        HUDChapterRow(
                            number: index + 1,
                            title: chapter.title ?? AppLanguage.string(.optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale),
                            time: PlayerTimeFormatter.formatHMS(chapter.time),
                            isCurrent: currentIndex == index
                        ) {
                            viewModel.jumpToChapter(at: chapter.time)
                            onSelect()
                        }
                    }
                }
            }
        }
        .focusSection()
        .background {
            CurrentChapterIndexReader(viewModel: viewModel, index: $currentIndex)
        }
    }
}

/// Non-focusable reader that observes `currentTime` in its own body and
/// forwards the current chapter index only when it changes.
private struct CurrentChapterIndexReader: View {
    let viewModel: PlayerViewModel
    @Binding var index: Int?

    var body: some View {
        let current = viewModel.chapters.lastIndex(where: { $0.time <= viewModel.currentTime })
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, newValue in
                index = newValue
            }
    }
}

private struct HUDChapterRow: View {
    let number: Int
    let title: String
    let time: String
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDChapterRowLabel(number: number, title: title, time: time, isCurrent: isCurrent)
        }
        .buttonStyle(HUDRowButtonStyle(cornerRadius: 8))
        .accessibilityLabel(title)
        .accessibilityValue(isCurrent ? Text(.playerHudCurrentlyPlaying) : Text(verbatim: ""))
    }
}

private struct HUDChapterRowLabel: View {
    let number: Int
    let title: String
    let time: String
    let isCurrent: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 16) {
            Text(verbatim: LocaleFormat.localized(String(format: "%02d", number)))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .foregroundStyle(isFocused ? .black.opacity(0.55) : .white.opacity(0.55))
                .monospacedDigit()
                .frame(width: 44, alignment: .leading)

            Text(title)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(isFocused ? .black : .white)
                .lineLimit(1)

            Spacer(minLength: 12)

            if isCurrent {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isFocused ? .black.opacity(0.8) : .white.opacity(0.8))
            }

            Text(time)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isFocused ? .black.opacity(0.65) : .white.opacity(0.65))
                .monospacedDigit()
        }
    }
}

// MARK: - Track row (shared by Audio + Subtitle panes)

private struct HUDTrackRow: View {
    let name: String
    let attributes: String?
    let isSelected: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDTrackRowLabel(name: name, attributes: attributes, isSelected: isSelected)
        }
        .buttonStyle(HUDRowButtonStyle(cornerRadius: 8))
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.35 : 1.0)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(isSelected ? Text(.playerMenuSelected) : Text(verbatim: ""))
    }

    /// Rows lead with the language, so the name alone reads "English" for
    /// every English track; VoiceOver hears the detail line too.
    private var accessibilityName: String {
        guard let attributes else { return name }
        return "\(name), \(attributes.replacingOccurrences(of: " · ", with: ", "))"
    }
}

private struct HUDTrackRowLabel: View {
    let name: String
    let attributes: String?
    let isSelected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(isFocused ? .black : .white)
                    .lineLimit(1)
                if let attributes {
                    Text(attributes)
                        .font(.system(size: 17))
                        .foregroundStyle(isFocused ? .black.opacity(0.62) : .white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isFocused ? .black : .white)
            }
        }
    }
}
#endif
