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
    @State private var videoPicker: HUDPickerPresentation<HUDVideoPane.Field>?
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
            videoPicker = nil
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
                HUDTabPill(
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
        .disabled(isReadOnlyPaneScrolled || subtitleOverlayActive || videoPicker != nil)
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
                HUDInfoPane(
                    viewModel: viewModel,
                    isAtTop: $readOnlyPaneIsAtTop,
                    onMoveToTabs: focusActiveTab
                )
            case .stats:
                HUDStatsPane(
                    viewModel: viewModel,
                    isAtTop: $readOnlyPaneIsAtTop,
                    onMoveToTabs: focusActiveTab
                )
            case .video:     HUDVideoPane(viewModel: viewModel, activePicker: $videoPicker)
            case .audio:     HUDAudioPane(viewModel: viewModel)
            case .subtitles:
                HUDSubtitlesPane(
                    viewModel: viewModel,
                    overlayActive: $subtitleOverlayActive,
                    showSubtitleSearchMenu: $showSubtitleSearchMenu,
                    showAITranslateMenu: $showAITranslateMenu
                )
            case .chapters:  HUDChaptersPane(viewModel: viewModel, onSelect: onDismiss)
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
        .tvPlayerGlassPanel(isDialog: false)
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

struct HUDTabPill: View {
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

struct HUDTabPillStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        HUDTabPillBody(configuration: configuration, isSelected: isSelected)
    }
}

struct HUDTabPillBody: View {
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
#endif
