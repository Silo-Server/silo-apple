/// Whether a bar focus drop that follows a sideways move closing a preview
/// should be undone.
///
/// Closing a preview can perturb focus in that same update, dropping the tab
/// the user just moved to. Only a drop inside a short window counts: armed
/// without limit, the next Down from a tab without a menu was pulled back to
/// the tab, because nothing had consumed the earlier close.
struct TVTopMenuCloseRepin {
    static let window: Duration = .milliseconds(100)

    private var deadline: ContinuousClock.Instant?

    mutating func arm(now: ContinuousClock.Instant) {
        deadline = now + Self.window
    }

    mutating func cancel() {
        deadline = nil
    }

    /// True once, for a drop that arrives while the window is open.
    mutating func consume(now: ContinuousClock.Instant) -> Bool {
        defer { deadline = nil }
        guard let deadline else { return false }
        return now < deadline
    }
}

#if os(tvOS)
import SwiftUI
import UIKit
import os

enum TVTopMenuLayout {
    /// Vertical clearance needed when a root tvOS page does not render a
    /// full-bleed hero behind the custom top menu.
    static let contentTopInset: CGFloat = 188
}

/// Publishes the on-screen bounds of each panel-bearing bar element so the
/// shell can anchor the cascade / profile panel under it (§5.3 "centered
/// under the tab", §5.8 "under the avatar"). One `Anchor` per element; the
/// shell resolves the open panel's anchor in its own coordinate space.
struct TVTopMenuAnchorKey: PreferenceKey {
    static let defaultValue: [TVTopMenuPanel: Anchor<CGRect>] = [:]

    static func reduce(
        value: inout [TVTopMenuPanel: Anchor<CGRect>],
        nextValue: () -> [TVTopMenuPanel: Anchor<CGRect>]
    ) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// True while the page shows a panel that owns focus, such as the channel
/// filter of the guide, or a list that waits for the rows above. The shell
/// disables the bar meanwhile, so a move past the edge can't land on a tab.
struct TVPagePanelOpenKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// True while the page's card focus is on a row below its first. Up from such
/// a row should land on the row above; when it reaches the bar instead (a
/// quick run of presses outran the rows loading above), the shell hands focus
/// back to the page's first row.
struct TVPageFocusBelowFirstRowKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// A library content type that can surface as a root tab (Skyline §3.1).
/// Tabs represent types, not server libraries — a type's tab appears only
/// if the profile can see at least one library of that type.
enum TVLibraryTabType: String, CaseIterable, Hashable {
    case movies
    case series
    case music
    case audiobooks

    /// The tab's label in the top bar.
    var label: LocalizedStringResource {
        switch self {
        case .movies: return .topBarMovies
        case .series: return .topBarSeries
        case .music: return .topBarMusic
        case .audiobooks: return .topBarAudiobooks
        }
    }

    var title: String { AppLanguage.string(label) }

    /// What VoiceOver reads for the tab's list of libraries.
    var librariesSpoken: LocalizedStringResource {
        switch self {
        case .movies: return .menuLibrariesMoviesSpoken
        case .series: return .menuLibrariesSeriesSpoken
        case .music: return .menuLibrariesMusicSpoken
        case .audiobooks: return .menuLibrariesAudiobooksSpoken
        }
    }

    /// SF Symbol for a library row of this type in the cascade level-1
    /// panel (§5.3). Per-library art isn't fetched there — the icon is a
    /// quiet type cue, mirroring the empty-state glyphs elsewhere.
    var systemImage: String {
        switch self {
        case .movies: return LibraryIcon.movies
        case .series: return LibraryIcon.series
        case .music: return LibraryIcon.music
        case .audiobooks: return LibraryIcon.audiobooks
        }
    }

    /// Whether a server library belongs under this tab. A mixed library
    /// (movies + series in one folder) belongs to both video tabs — it stays
    /// one browsable library, reachable from either dropdown.
    func matches(_ library: Library) -> Bool {
        switch self {
        case .movies: return library.isMovieLibrary || library.isMixedLibrary
        case .series: return library.isSeriesLibrary || library.isMixedLibrary
        case .music: return library.type == "music"
        case .audiobooks: return library.isAudiobookLibrary
        }
    }
}

enum TVRootDestination: Hashable {
    case home
    case recommendations
    case libraryType(TVLibraryTabType)
    case calendar
    /// The Live TV guide, shown while the server has TV channels on and the
    /// profile may use them.
    case liveTV

    var panel: TVTopMenuPanel? {
        switch self {
        case .libraryType, .recommendations: return .root(self)
        case .home, .calendar, .liveTV: return nil
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .home: return .topBarHome
        case .recommendations: return .topBarForYou
        case .libraryType(let type): return type.label
        case .calendar: return .topBarCalendar
        case .liveTV: return .tvTitle
        }
    }

    /// The tab in accessibility identifiers and `AgentState`, the same in
    /// every language.
    var name: String {
        switch self {
        case .home: "home"
        case .recommendations: "recommendations"
        case .libraryType(let type): "library.\(type.rawValue)"
        case .calendar: "calendar"
        case .liveTV: "liveTV"
        }
    }

    /// The fixed Apple TV bar, matching Android TV and Roku: Home, a tab per
    /// library type the profile can see, For You, Calendar and Live TV when
    /// available. Search and the profile avatar sit outside this list.
    static func visibleRoots(
        libraries: [Library],
        showAudiobooks: Bool,
        liveTVEnabled: Bool = false
    ) -> [TVRootDestination] {
        let types = TVLibraryTabType.allCases.filter { type in
            (type != .audiobooks || showAudiobooks)
                && libraries.contains(where: { type.matches($0) })
        }
        return [.home] + types.map(TVRootDestination.libraryType)
            + [.recommendations, .calendar] + (liveTVEnabled ? [.liveTV] : [])
    }
}

/// Skyline top bar: wordmark left, search + the root tabs centered
/// (search sits left of the first root; the tabs stay screen-centered), profile
/// avatar right (§5.1). The bar is custom on purpose — the system
/// `TabView` sidebar steals leftward focus — and draws no background band;
/// it floats over each page's own scrim and dims to 70% while focus is
/// down in the content zone.
struct TVTopMenuBar: View {
    /// Search leads the bar, so the press toward the tabs swaps in RTL.
    @Environment(\.layoutDirection) private var layoutDirection
    let roots: [TVRootDestination]
    let selectedRoot: TVRootDestination
    let currentProfile: UserProfile?
    @Binding var isMenuFocused: Bool
    /// The menu-bearing element focus rests on: a library tab, For You, or the
    /// avatar. The shell keeps the page out of reach of a native Down while
    /// this is set, so Down from one of them always goes to its menu.
    @Binding var focusedPanelElement: TVTopMenuPanel?
    /// Content owns focus. The bar stays focusable so a native Up (a click or
    /// a touch-surface swipe) can reach it; this only stops the bar from
    /// claiming or re-pinning focus on its own.
    let isFocusSuppressed: Bool
    /// True for the brief window while the shell hands focus down to content.
    /// The bar is disabled then so the engine's repair from the resigning tab
    /// cannot land back in the bar and cancel the hand-down.
    var isLockedForContentHandoff: Bool = false
    let focusRequest: Int
    /// Bumped when the shell has determined the bar's `@FocusState` is stale —
    /// the engine dropped focus without the bar observing it, so no suppression
    /// transition will clear it. Drops the bar's focus state without asking for
    /// focus back.
    var focusResetRequest: Int = 0
    /// Bar element to focus on the next `focusRequest` bump, overriding the
    /// default of the selected tab. The shell sets this so Menu-ing out of a
    /// panel returns focus to the *panel's* tab/avatar (§7), not whatever
    /// root happens to be selected.
    var focusRequestTarget: TVTopMenuPanel? = nil
    /// The tabs changed: focus moves to the selected tab only if the element
    /// that had it is gone.
    var focusRequestKeepsFocus = false
    /// The element focus is on its way back to after a menu closed. Until it
    /// lands, only that element draws focus: the engine first parks focus on
    /// another bar element (the selected tab, or Search), and drawing that
    /// stop flashed the wrong tab for a frame or two.
    var focusReturnPending: TVTopMenuPanel? = nil
    /// Which bar element currently has an anchored panel open (the host
    /// owns the panel; the bar only drives the dwell + hand-off). When set
    /// to the focused element, its capsule drops from inverted to
    /// `chrome.selected` once focus descends into the panel.
    let openPanel: TVTopMenuPanel?
    /// True once focus has descended from the bar into the open panel —
    /// the tab/avatar then reads as selected, not focused (§5.1).
    let panelHasFocus: Bool
    /// True while the panel is in focus-owning (entered) mode, as opposed to a
    /// passive dwell preview. Unlike `panelHasFocus` — which flips false for a
    /// frame whenever the panel's row focus is momentarily perturbed and lags
    /// behind the engine by a render pass — this is set once when the host
    /// hands focus in and stays true until the panel closes. The bar uses it
    /// to stay passive: in entered mode a `focusedItem` drop to nil means the
    /// panel claimed focus, so the bar must NOT re-pin to the tab. Re-pinning
    /// there starts a tug-of-war with the panel's own `@FocusState` (the entry
    /// oscillation that made d-pad navigation into the flyout flaky).
    let panelEntersFocus: Bool
    /// True while the entered menu's own tab (or the avatar) stays focusable.
    /// Focus can then move from the menu straight back to it: natively on Up
    /// from a dropdown's first row, or by the shell's request. With the whole
    /// bar inert, leaving a menu meant closing it, letting the engine pick a
    /// bar element, and correcting that a frame later, which flashed.
    var isPanelAnchorLive = false
    let onSelectRoot: (TVRootDestination) -> Void
    let onSearch: () -> Void
    /// A bar element rested under focus for the dwell interval, or focus
    /// left every dwellable element (`nil` → close any open panel). §5.3.
    let onDwell: (TVTopMenuPanel?) -> Void
    /// D-pad down on a panel-bearing element (library tab or avatar): the
    /// host opens its panel if needed and hands focus in (§5.3). Takes the
    /// element so the host routes to the right panel.
    let onEnterPanel: (TVTopMenuPanel) -> Void
    /// D-pad down on a bar element with no panel (Home, Calendar, Search):
    /// the host hands focus to the page's first (left-most) item instead of
    /// letting the engine pick whichever card sits geometrically under the
    /// centered tab.
    let onEnterContent: () -> Void
    /// Press on the profile avatar opens the profile panel and enters it
    /// immediately; dwell only previews it.
    let onProfilePressed: () -> Void
    /// Focus left the bar through normal focus movement into page content.
    /// The shell records that content owns focus again.
    let onContentFocusHandoff: () -> Void
    /// A screen of the whole app is up. Focus that leaves for it is no move of
    /// the viewer's, and comes back by itself.
    var isCovered = false
    /// Focus came back from the entered menu to its own tab or the avatar.
    var onReturnFromPanel: () -> Void = {}
    var onExit: (() -> Void)? = nil

    @FocusState private var focusedItem: TVTopMenuFocus?
    /// Dwell timer keyed on the focused element; cancelled on every focus
    /// move so bar sweeps never open a panel (§5.3, Open-Q5/Q7).
    @State private var dwellTask: Task<Void, Never>?
    /// The last bar element focus actually settled on. Used to restore focus
    /// when opening/closing the dropdown overlay transiently drops it.
    @State private var lastBarFocus: TVTopMenuFocus?
    /// Armed when a sideways move closes the open panel: a focus drop right
    /// after it is spurious and is re-pinned to the tab the user moved to.
    @State private var closeRepin = TVTopMenuCloseRepin()
    /// The element whose panel the user just explicitly closed (Menu/Back).
    /// Focus returns to it, but the dwell timer must NOT auto-reopen the panel
    /// they just dismissed — that's the "closes then immediately reopens"
    /// awkwardness. Cleared the instant focus moves to a *different* element,
    /// so resting here again later still opens it normally.
    @State private var dwellSuppressedElement: TVTopMenuFocus?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Tab spoken labels and hints resolve through `AppLanguage.string`;
    /// reading the locale redraws them when the app language changes.
    @Environment(\.locale) private var locale
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "TVFocus"
    )

    var body: some View {
        ZStack(alignment: .top) {
            tabCluster

            HStack(spacing: 0) {
                wordmark

                Spacer(minLength: SiloTheme.Skyline.tabSpacing)

                profileButton
            }
        }
        .frame(height: SiloTheme.Skyline.barHeight)
        .padding(.horizontal, SiloTheme.Skyline.safeAreaX)
        .padding(.top, SiloTheme.Skyline.barTopInset)
        .frame(maxWidth: .infinity, alignment: .top)
        .ignoresSafeArea(edges: [.top, .horizontal])
        // The bar dims only while focus is down in the content zone (§5.1).
        // An open panel keeps it fully lit — focus has merely descended into
        // the dropdown, and dimming the bar there greys out the panel's own
        // anchor tab and reads as a heavy "everything went dark" state.
        .opacity(isMenuFocused || openPanel != nil ? 1.0 : SiloTheme.Skyline.barDimmedOpacity)
        // Reduce Motion snaps the bar dim/restore as focus enters/leaves
        // the content zone (§5.1; §4.2 acceptance: no drift animations).
        .animation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration), value: isMenuFocused)
        // Up from the page enters the bar natively and lands on the selected
        // tab, not on whichever tab sits above the focused card. The priority
        // has to be `.userInitiated` for a directional move to honor it.
        .defaultFocus($focusedItem, defaultBarFocus, priority: .userInitiated)
        .focusSection()
        // An entered menu disables the whole bar until its anchor goes live.
        // That is what moves focus off the tab while the shell hands it into
        // the menu: disabling only the focused tab left focus sitting on it.
        // Once the anchor is live the bar is inert element by element
        // (`isInertBehindMenu`), so only the anchor can take focus back.
        .disabled(isLockedForContentHandoff || (panelEntersFocus && !isPanelAnchorLive))
        // Menu handling must not be conditionally wrapped around the focused
        // tab buttons. Toggling an `onExitCommand` ancestor when `openPanel`
        // changes invalidates tvOS focus and produces the preview-open flash.
        .background(
            TVWindowMenuPressCatcher(
                isActive: shouldCaptureExitPress,
                onExit: handleExitPress
            )
            .frame(width: 0, height: 0)
        )
        .onChange(of: isFocusSuppressed) { _, newValue in
            if newValue {
                focusedItem = nil
                // Focus left the bar for content; a later return to any tab
                // should dwell-open normally, so drop any close-suppression.
                dwellSuppressedElement = nil
            }
        }
        .onChange(of: focusResetRequest) { _, _ in
            // Clear the re-pin flags first: the bar has no focus to defend
            // here, and letting the nil write below take the re-pin branch
            // would have the bar grab focus the shell is handing elsewhere.
            closeRepin.cancel()
            dwellSuppressedElement = nil
            dwellTask?.cancel()
            focusedItem = nil
        }
        .onChange(of: focusRequest) { _, _ in
            let target = focusRequestTarget.map { String(describing: $0) } ?? "nil"
            Self.logger.debug("topMenu.focusRequest request=\(focusRequest, privacy: .public) suppressed=\(isFocusSuppressed, privacy: .public) target=\(target, privacy: .public)")
            requestMenuFocus()
        }
        .onChange(of: isMenuFocused) { _, newValue in
            // Don't release the bar's own focus when the *panel* is what's
            // taking it (panelHasFocus): the panel claims focus through its
            // own @FocusState and the system clears ours. Nulling here first
            // leaves a frame with nothing focused, which tvOS repairs to the
            // Home tab — the flash / focus reset. Content hand-off still nulls
            // via the isFocusSuppressed handler above.
            if !newValue && !panelHasFocus {
                focusedItem = nil
            }
        }
        .onChange(of: panelHasFocus) { _, newValue in
            // A panel that lost focus while no bar element holds it leaves the
            // next owner to the shell. Menu/Back claims the bar there before
            // its focus request lands a turn later; writing false here dropped
            // that request, so focus stayed wherever the engine's repair put
            // it: on the page for a grid, on the tab only after a detour
            // through Search for a row feed.
            if newValue {
                isMenuFocused = false
            } else if focusedItem != nil {
                isMenuFocused = true
            }
        }
        .onChange(of: focusedItem) { _, newValue in
            if newValue == nil, isCovered {
                dwellTask?.cancel()
                return
            }
            let item = newValue.map { String(describing: $0) } ?? "nil"
            Self.logger.debug("topMenu.focus item=\(item, privacy: .public) panelHasFocus=\(panelHasFocus, privacy: .public) panelEntersFocus=\(panelEntersFocus, privacy: .public)")
            focusedPanelElement = dwellTarget(for: newValue)
            if let newValue {
                lastBarFocus = newValue
                closeRepin.cancel()
                // Back from the entered menu to its own tab. The shell decides
                // whether the menu stays up as a preview or closes; no dwell
                // either way, the menu is already showing.
                if panelEntersFocus, let openPanel, newValue.matches(panel: openPanel) {
                    isMenuFocused = true
                    dwellTask?.cancel()
                    onReturnFromPanel()
                    return
                }
                isMenuFocused = !panelHasFocus
                scheduleDwell(for: newValue)
                return
            }
            // Entered mode: the panel claimed focus; stay passive (see
            // `panelEntersFocus`).
            if panelEntersFocus {
                isMenuFocused = false
                dwellTask?.cancel()
                return
            }
            // A suppressed bar must never take focus back. The shell suppresses
            // before handing focus down, and the watchdog's reset arrives while
            // suppression is already true with a passive preview still open —
            // exactly the `spuriousFromOpenPreview` shape — so an ungated re-pin
            // would undo the repair and re-strand the remote. Drop the re-pin
            // flag with it so it can't fire on a later legitimate nil write.
            if isFocusSuppressed {
                isMenuFocused = false
                closeRepin.cancel()
                dwellTask?.cancel()
                return
            }
            // Down from a tab moved focus into its previewed menu natively, by
            // a click or a swipe. The page is out of reach while a preview is
            // open, so a focused item here can only be in the menu. Tell the
            // shell the menu is entered instead of pulling focus back.
            if let openPanel, !panelHasFocus, TVFocusSystemProbe.focusedItem() != nil {
                isMenuFocused = false
                closeRepin.cancel()
                dwellTask?.cancel()
                onEnterPanel(openPanel)
                return
            }
            // Opening OR closing the dropdown overlay perturbs the focus graph
            // and makes tvOS drop the bar's @FocusState, repairing to the Home
            // tab (the flash). When that's why we lost focus — a preview panel
            // is open, or a sideways move just closed one — re-pin to the tab
            // the user is actually on in the same transaction. Deferring this by
            // one main-queue turn leaves a visible frame where tvOS repairs
            // focus back to Home. A legit leave (down into the page, Menu out)
            // has neither flag, so it falls through and focus is allowed to go.
            let spuriousFromOpenPreview = openPanel != nil && !panelHasFocus
            let spuriousAfterClose = closeRepin.consume(now: .now)
            if (spuriousFromOpenPreview || spuriousAfterClose), let target = lastBarFocus {
                focusedItem = target
                return
            }
            isMenuFocused = false
            scheduleDwell(for: nil)
            if !panelHasFocus {
                onContentFocusHandoff()
            }
        }
        .onDisappear {
            dwellTask?.cancel()
            focusedPanelElement = nil
        }
    }

    // MARK: - Clusters

    /// Brand logo (mark + wordmark asset), sized to the bar row so it sits
    /// on the same centre line as the tab capsules and trailing icons.
    private var wordmark: some View {
        SiloWordmarkView(width: SiloTheme.Skyline.wordmarkWidth)
            .frame(height: SiloTheme.Skyline.barHeight)
            .accessibilityHidden(true)
    }

    private var tabCluster: some View {
        ViewThatFits(in: .horizontal) {
            centeredTabCluster()
            if roots.contains(.liveTV) { centeredTabCluster(compact: true) }
            scrollingTabCluster
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .frame(height: SiloTheme.Skyline.barHeight)
    }

    /// Keep the ordinary menu as one native focus row. Besides preserving the
    /// Skyline screen-centered composition, this gives Search and Home direct
    /// focus adjacency instead of separating them with a scroll container.
    /// With Live, languages with long labels use the compact row before they scroll.
    private func centeredTabCluster(compact: Bool = false) -> some View {
        HStack(spacing: compact ? 4 : SiloTheme.Skyline.tabSpacing) {
            searchButton

            ForEach(Array(roots.enumerated()), id: \.element) { index, root in
                rootButton(root, index: index, count: roots.count, compact: compact)
            }

            // Balance Search so the roots themselves remain screen-centered.
            Color.clear
                .frame(
                    width: SiloTheme.Skyline.barIconSize,
                    height: SiloTheme.Skyline.barIconSize
                )
                .accessibilityHidden(true)
        }
        // `ViewThatFits` must measure the row's intrinsic width so it can
        // select the scrolling fallback only when the tabs overflow. With the
        // extra Live tab, the wordmark and the avatar need their room too.
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, roots.contains(.liveTV) ? SiloTheme.Skyline.wordmarkWidth + SiloTheme.Skyline.tabSpacing : 0)
    }

    /// Long customized menus keep Search fixed and scroll only the roots.
    private var scrollingTabCluster: some View {
        HStack(spacing: SiloTheme.Skyline.tabSpacing) {
            searchButton

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: SiloTheme.Skyline.tabSpacing) {
                        ForEach(Array(roots.enumerated()), id: \.element) { index, root in
                            rootButton(root, index: index, count: roots.count)
                                .id(TVTopMenuFocus.root(root))
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollClipDisabled()
                .onChange(of: focusedItem) { _, item in
                    guard let item, case .root = item else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                        proxy.scrollTo(item, anchor: .center)
                    }
                }
                .onChange(of: selectedRoot) { _, root in
                    proxy.scrollTo(TVTopMenuFocus.root(root), anchor: .center)
                }
            }
        }
        // Search and Profile stay fixed while only the customizable roots
        // scroll through the center lane.
        .padding(.horizontal, 150)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Tabs

    private func rootButton(_ root: TVRootDestination, index: Int, count: Int, compact: Bool = false) -> some View {
        // While its panel owns focus the tab reads as selected, not focused
        // (§5.1) — the inverted look transfers to the panel row.
        let panelOwnsFocus = panelHasFocus && openPanel == .root(root)
        let isFocused = drawsFocus(.root(root))
        let isSelected = selectedRoot == root || panelOwnsFocus

        return Button {
            selectRootFromMenu(root)
        } label: {
            Text(root.title)
                .font(.system(size: compact ? 24 : SiloTheme.Skyline.tabLabelSize, weight: .semibold))
                .foregroundStyle(tabForeground(isSelected: isSelected, isFocused: isFocused))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 260)
                .padding(.horizontal, compact ? 18 : SiloTheme.Skyline.tabPaddingHorizontal)
                .padding(.vertical, SiloTheme.Skyline.tabPaddingVertical)
                .modifier(TVTopMenuCapsuleChrome(isSelected: isSelected, isFocused: isFocused))
        }
        .buttonStyle(.siloFlat)
        .focused($focusedItem, equals: .root(root))
        .disabled(isInertBehindMenu(.root(root)))
        // A ScrollView is its own focus region on tvOS. At its leading edge,
        // explicitly hand Left back to the fixed Search anchor.
        .modifier(TVTopMenuLeadingBoundaryHandler(isLeading: index == 0) {
            focusedItem = .search
        })
        // Down opens this tab's cascade panel (if a dwell hasn't already)
        // and hands focus straight into it, so the move never escapes to the
        // page content behind the bar. Tabs without a panel (Home, Calendar)
        // hand focus to the page's first item instead, so down always lands
        // on the left-most card rather than whichever card the engine finds
        // geometrically under the centered tab. Fires only when the engine
        // can't move focus within the bar — i.e. the bar is a single row, so
        // down always reaches here.
        // The handler is attached unconditionally and `canOpenPanel` is keyed
        // on the tab *kind* — invariant, so opening a panel never restructures
        // this focused button (which dropped focus).
        .modifier(TVTopMenuDownHandler(
            canOpenPanel: root.panel != nil,
            onDown: { onEnterPanel(.root(root)) },
            onDownToContent: onEnterContent,
            // Live is the last tab. Its way on to the avatar has to share
            // the one handler.
            onTrailing: root == .liveTV ? { focusedItem = .profile } : nil
        ))
        // Panel-bearing tabs publish their bounds so the shell can center the
        // anchored dropdown under them (§5.3); other tabs have no panel.
        .modifier(TVTopMenuAnchorPublisher(panel: root.panel))
        // Debug-overlay hint: SwiftUI's content→menu section hop lands on
        // the selected tab, but that rule is invisible to the focus
        // engine — the selected tab publishes its frame so the overlay
        // can mark it as the Up destination. Renders nothing when the
        // overlay setting is off; debug builds only.
        #if DEBUG
        .background(TVFocusDebugTabFramePublisher(isSelected: selectedRoot == root))
        #endif
        .accessibilityLabel(.topBarTabSpoken(AppLanguage.string(root.title), index + 1, count))
        .accessibilityIdentifier("tab.\(root.name)")
        .accessibilityHint(rootPanelHint(for: root))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// While a menu is entered, every bar element is inert except, when the
    /// shell keeps it live, the menu's own anchor.
    private func isInertBehindMenu(_ item: TVTopMenuFocus) -> Bool {
        guard panelEntersFocus else { return false }
        guard isPanelAnchorLive, let openPanel else { return true }
        return !item.matches(panel: openPanel)
    }

    /// Where a move into the bar lands: the selected tab from the page, the
    /// menu's own anchor from an entered menu.
    private var defaultBarFocus: TVTopMenuFocus {
        if panelEntersFocus, let openPanel {
            return TVTopMenuFocus(anchorOf: openPanel)
        }
        return .root(selectedRoot)
    }

    /// Whether a bar element shows the focused look. Focus down in a menu
    /// leaves its tab looking selected, and a pending return draws only on
    /// its destination (`focusReturnPending`).
    private func drawsFocus(_ item: TVTopMenuFocus) -> Bool {
        guard focusedItem == item, !panelHasFocus else { return false }
        guard let focusReturnPending else { return true }
        return item.matches(panel: focusReturnPending)
    }

    private func rootPanelHint(for root: TVRootDestination) -> String {
        switch root {
        case .libraryType:
            return AppLanguage.string(.topBarHintLibraries)
        case .recommendations:
            return AppLanguage.string(.topBarHintForYou)
        case .home, .calendar, .liveTV:
            return ""
        }
    }

    private func tabForeground(isSelected: Bool, isFocused: Bool) -> Color {
        if isFocused { return .siloBackground }
        if isSelected { return .white }
        return .white.opacity(0.62)
    }

    private func selectRootFromMenu(_ root: TVRootDestination) {
        onSelectRoot(root)
        DispatchQueue.main.async {
            focusedItem = nil
        }
    }

    private func requestMenuFocus(attempt: Int = 0) {
        guard !isFocusSuppressed else {
            Self.logger.debug("topMenu.requestMenuFocus blocked suppressed=true")
            return
        }
        switch focusRequestTarget {
        // A non-nil target means focus is returning from an explicit panel
        // close (focusTopMenuIfVisible(focusing:) is only called that way).
        // Mark it so the dwell timer doesn't immediately reopen what the
        // user just dismissed. A target-less request (Up/Menu from content)
        // leaves dwell enabled — resting on a tab there should preview it.
        case .root(let root):
            dwellSuppressedElement = .root(root)
            focusedItem = .root(root)
        case .profile:
            dwellSuppressedElement = .profile
            focusedItem = .profile
        case .none:
            if focusRequestKeepsFocus, let focusedItem, isInBar(focusedItem) { return }
            focusedItem = .root(selectedRoot)
        }
        let item = focusedItem.map { String(describing: $0) } ?? "nil"
        Self.logger.debug("topMenu.requestMenuFocus focusedItem=\(item, privacy: .public)")

        // A quick Siri Remote swipe can make the focus engine finish its row
        // repair after this write. Re-assert only if the bar still owns the
        // handoff and the claim was actually dropped; once focus lands—or the
        // user moves away—the retry cancels itself and never fights navigation.
        guard attempt < 2 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard !isFocusSuppressed,
                  isMenuFocused,
                  focusedItem == nil else { return }
            requestMenuFocus(attempt: attempt + 1)
        }
    }

    private func isInBar(_ item: TVTopMenuFocus) -> Bool {
        guard case .root(let root) = item else { return true }
        return roots.contains(root)
    }

    // MARK: - Search

    private var searchButton: some View {
        let isFocused = drawsFocus(.search)

        return Button(action: onSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 27, weight: .semibold))
                .foregroundStyle(isFocused ? Color.siloBackground : .white.opacity(0.62))
                .frame(
                    width: SiloTheme.Skyline.barIconSize,
                    height: SiloTheme.Skyline.barIconSize
                )
                .modifier(TVTopMenuCapsuleChrome(isSelected: false, isFocused: isFocused))
        }
        .buttonStyle(.siloFlat)
        .focused($focusedItem, equals: .search)
        .disabled(isInertBehindMenu(.search))
        // The inverse boundary keeps Search usable in the scrolling fallback;
        // in the centered layout the native focus graph resolves this first.
        // Down hands focus to the page's first item, matching the tabs.
        .onMoveCommand { direction in
            switch direction.inLayout(layoutDirection) {
            case .right:
                guard let firstRoot = roots.first else { return }
                focusedItem = .root(firstRoot)
            case .down:
                onEnterContent()
            default:
                break
            }
        }
        .accessibilityLabel(.topBarSearch)
        .accessibilityIdentifier("toolbar.search")
    }

    // MARK: - Profile

    private var profileButton: some View {
        // The avatar keeps its focus ring while the profile panel is open
        // and focus is still on the avatar; once focus descends into the
        // panel the ring drops (the panel rows carry focus then, §5.8).
        let isFocused = drawsFocus(.profile)

        return Button {
            // Press opens and enters immediately (§5.8); dwell only previews.
            onProfilePressed()
        } label: {
            ProfileAvatarView(
                avatar: currentProfile?.avatarEmoji,
                imageUrl: currentProfile?.avatarImageUrl,
                name: currentProfile?.name ?? "",
                size: SiloTheme.Skyline.barIconSize,
                backgroundColor: Color.white.opacity(0.18),
                textColor: .white
            )
            .overlay {
                Circle()
                    .strokeBorder(Color.white, lineWidth: isFocused ? 3 : 0)
            }
            // Reduce Motion drops the focus scale so the avatar snaps (§4.2).
            .scaleEffect(isFocused && !reduceMotion ? 1.05 : 1.0)
            .focusEffectDisabled()
            .animation(reduceMotion ? nil : SiloTheme.springAnimation, value: isFocused)
        }
        .buttonStyle(.siloFlat)
        .focused($focusedItem, equals: .profile)
        .disabled(isInertBehindMenu(.profile))
        .modifier(TVTopMenuDownHandler(
            canOpenPanel: true,
            onDown: { onEnterPanel(.profile) },
            onDownToContent: onEnterContent
        ))
        .modifier(TVTopMenuAnchorPublisher(panel: .profile))
        .accessibilityLabel(.topBarProfileButton)
        .accessibilityIdentifier("toolbar.profile")
        .accessibilityHint(.topBarHintProfile)
    }

    private var shouldCaptureExitPress: Bool {
        // The Live player and search cover the bar and own Back.
        !isFocusSuppressed && !(selectedRoot == .liveTV && isLockedForContentHandoff)
            && focusedItem != nil
            && !panelHasFocus
            && (openPanel != nil || isFocusedAwayFromHome || onExit != nil)
    }

    /// Menu handler for the bar: closes a dwell-open panel first (§5.3
    /// "Menu closes"), otherwise runs the page-level bar exit. This is captured
    /// by `TVWindowMenuPressCatcher` instead of `.onExitCommand` so changing
    /// `openPanel` never rewrites the focused tab's SwiftUI ancestor chain.
    private func handleExitPress() {
        let item = focusedItem.map { String(describing: $0) } ?? "nil"
        Self.logger.debug("topMenu.exitPress focusedItem=\(item, privacy: .public) openPanel=\(openPanel != nil, privacy: .public) selectedRoot=\(String(describing: selectedRoot), privacy: .public)")
        if openPanel != nil {
            onDwell(nil)
            return
        }
        if isFocusedAwayFromHome, selectedRoot == .home {
            focusedItem = .root(.home)
            isMenuFocused = true
            return
        }
        onExit?()
    }

    private var isFocusedAwayFromHome: Bool {
        focusedItem != nil && focusedItem != .root(.home)
    }

    // MARK: - Dwell (§5.3, §5.8)

    /// Restart the dwell timer whenever focus settles on a new bar
    /// element. A library tab or the profile avatar opens its panel after
    /// the dwell interval; any other element (or losing focus) closes any
    /// open panel immediately. Cancelled on every focus move so a sweep
    /// across the bar never opens a panel (Open-Q5/Q7).
    private func scheduleDwell(for item: TVTopMenuFocus?) {
        dwellTask?.cancel()

        // Moving focus to a *different bar element* — another tab, or the
        // search button — closes the open panel right away (§5.3: "moving
        // sideways to another tab closes it"), so it doesn't linger during
        // the new element's dwell. Once the panel is expected to own focus,
        // ignore top-bar repairs: tvOS may briefly re-home to Home while
        // the panel row focus claim is being applied.
        if let openPanel, !panelHasFocus, let item, !item.matches(panel: openPanel) {
            // With a menu already showing, the next element's menu replaces it
            // at once, as in a desktop menu bar. The dwell only guards the
            // first menu, so a sweep across a quiet bar opens nothing.
            if let target = dwellTarget(for: item) {
                dwellSuppressedElement = nil
                closeRepin.arm(now: .now)
                onDwell(target)
                return
            }
            onDwell(nil)
            // Closing the panel can perturb focus and drop the tab we just
            // moved to; arm the re-pin for a drop that follows right away.
            closeRepin.arm(now: .now)
        }

        // Don't auto-reopen a panel the user just explicitly closed: Menu/Back
        // returns focus to its tab, and resting there would otherwise re-trip
        // the dwell. Once focus has moved on to a *different* element, drop the
        // suppression so normal dwell resumes.
        if let suppressed = dwellSuppressedElement {
            if suppressed == item { return }
            dwellSuppressedElement = nil
        }

        guard let target = dwellTarget(for: item) else { return }

        dwellTask = Task { @MainActor in
            try? await Task.sleep(
                nanoseconds: SiloTheme.Skyline.cascadeDwellMilliseconds * 1_000_000
            )
            guard !Task.isCancelled else { return }
            // Confirm focus is still on the same element before opening —
            // a late move that didn't cancel in time must not fire.
            guard focusedItem == item else { return }
            onDwell(target)
        }
    }

    /// Maps a focused bar element to the panel it should dwell-open, or
    /// `nil` for elements with no panel (wordmark/search/non-library tabs).
    private func dwellTarget(for item: TVTopMenuFocus?) -> TVTopMenuPanel? {
        switch item {
        case .root(let root):
            return root.panel
        case .profile:
            return .profile
        case .search, .none:
            return nil
        }
    }
}

/// Which bar element an anchored panel is attached to (§5.3/§5.8).
enum TVTopMenuPanel: Hashable {
    case root(TVRootDestination)
    case profile
}

private enum TVTopMenuFocus: Hashable {
    case root(TVRootDestination)
    case search
    case profile

    init(anchorOf panel: TVTopMenuPanel) {
        switch panel {
        case .root(let root): self = .root(root)
        case .profile: self = .profile
        }
    }

    /// Whether this focused element is the anchor of the given open panel —
    /// i.e. focus is still "on" that panel's tab/avatar, not a sibling.
    func matches(panel: TVTopMenuPanel) -> Bool {
        switch (self, panel) {
        case let (.root(a), .root(b)): return a == b
        case (.profile, .profile): return true
        default: return false
        }
    }
}

/// Capsule chrome for top-bar tabs and the search button (§5.1):
/// resting = bare label, selected = `chrome.selected` capsule, focused =
/// inverted white capsule. Focus inversion is the platform grammar — no
/// outline ring, no system halo.
private struct TVTopMenuCapsuleChrome: ViewModifier {
    let isSelected: Bool
    let isFocused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(Capsule().fill(fillColor))
            .overlay {
                Capsule().strokeBorder(borderColor, lineWidth: 1)
            }
            .focusEffectDisabled()
            // A short fade keeps the highlight on the tab the remote is on. The
            // shared 0.35 s spring left several capsules mid-fade during a
            // sweep, so the highlight trailed the presses. Reduce Motion snaps
            // the inversion (§4.2).
            .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration), value: isFocused)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isSelected)
    }

    private var fillColor: Color {
        if isFocused { return .white }
        if isSelected { return .siloChromeSelectedFill }
        return .clear
    }

    private var borderColor: Color {
        if isFocused { return .clear }
        if isSelected { return .siloChromeSelectedBorder }
        return .clear
    }
}

/// Shared surface for every Skyline anchored menu (§5.3 cascade + flyout,
/// §5.8 profile) so they read as one family. A frosted material base under
/// a near-opaque vertical tint — lighter at the top, as if lit from above —
/// finished with a gradient hairline that brightens along the top lip and a
/// two-layer shadow (a tight contact shadow under a broad ambient one) so
/// the panel floats over the page on its own depth rather than needing a
/// page scrim to darken everything behind it.
struct TVSkylinePanelChrome: ViewModifier {
    var cornerRadius: CGFloat = SiloTheme.Skyline.dropdownCornerRadius
    /// Set where a video can play beside or under the panel. See `siloPlayerGlass`.
    /// Keep it the same while the panel is open: a change rebuilds the content.
    var overVideo = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return surface(content, in: shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.22),
                            Color.white.opacity(0.05),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
            .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            .shadow(color: .black.opacity(0.55), radius: 40, y: 24)
    }

    @ViewBuilder private func surface(_ content: Content, in shape: some Shape) -> some View {
        if overVideo {
            content.siloPlayerGlass(in: shape, tint: Color.siloGlassStrong)
        } else {
            content.siloGlass(in: shape, tint: Color.siloGlassStrong)
        }
    }
}

/// Hands d-pad **down** on a panel-bearing bar element (library tab or
/// avatar) to the host, which opens the element's panel if needed and moves
/// focus into it (§5.3). Toggling the attachment on a focused button rebuilds
/// its subtree and drops `@FocusState`, so it is keyed on the invariant kind
/// (`canOpenPanel`), never on whether the panel is open. The live open/enter
/// decision is in the closure.
///
/// Elements without a panel route Down to `onDownToContent`, so the shell
/// hands focus to the page's first item instead of the engine landing on
/// whichever card is geometrically nearest the centered tab.
///
/// A second `onMoveCommand` on a bar element swallows its Down: only the inner
/// one hears a press. `onTrailing` therefore belongs here, for a last tab in
/// the scrolling layout, which Right cannot leave natively.
private struct TVTopMenuDownHandler: ViewModifier {
    let canOpenPanel: Bool
    let onDown: () -> Void
    let onDownToContent: () -> Void
    var onTrailing: (() -> Void)?
    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content.onMoveCommand { direction in
            if let onTrailing, direction.inLayout(layoutDirection) == .right { return onTrailing() }
            guard direction == .down else { return }
            if canOpenPanel {
                onDown()
            } else {
                onDownToContent()
            }
        }
    }
}

/// The scrolling overflow layout puts its roots in a separate focus region
/// from the fixed Search button. This boundary reconnects the two regions
/// without taking ownership of ordinary movement inside either one.
private struct TVTopMenuLeadingBoundaryHandler: ViewModifier {
    let isLeading: Bool
    let onMoveLeft: () -> Void
    @Environment(\.layoutDirection) private var layoutDirection

    @ViewBuilder
    func body(content: Content) -> some View {
        if isLeading {
            content.onMoveCommand { direction in
                if direction.inLayout(layoutDirection) == .left { onMoveLeft() }
            }
        } else {
            content
        }
    }
}

/// Publishes a bar element's bounds into `TVTopMenuAnchorKey` so the shell
/// can anchor its panel. A `nil` panel publishes nothing (elements with no
/// panel).
private struct TVTopMenuAnchorPublisher: ViewModifier {
    let panel: TVTopMenuPanel?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let panel {
            content.anchorPreference(key: TVTopMenuAnchorKey.self, value: .bounds) {
                [panel: $0]
            }
        } else {
            content
        }
    }
}

/// Window-level Menu press capture. A SwiftUI `.onExitCommand` fires only
/// while its view holds focus, and adding or removing one around a focused
/// view rebuilds that view's ancestor chain. This recognizer stays mounted
/// and declines the press while inactive, so the system Menu behavior still
/// passes through (on Home, for the top bar).
struct TVWindowMenuPressCatcher: UIViewRepresentable {
    var isActive = true
    var onExit: () -> Void

    func makeUIView(context: Context) -> TVWindowMenuPressUIView {
        let view = TVWindowMenuPressUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: TVWindowMenuPressUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: TVWindowMenuPressUIView) {
        view.isActive = isActive
        view.onExit = onExit
    }
}

final class TVWindowMenuPressUIView: UIView, UIGestureRecognizerDelegate {
    var isActive = false
    var onExit: () -> Void = {}

    private weak var attachedWindow: UIWindow?
    private var recognizer: UITapGestureRecognizer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachRecognizerIfNeeded()
    }

    deinit {
        detachRecognizer()
    }

    private func attachRecognizerIfNeeded() {
        guard attachedWindow !== window else { return }
        detachRecognizer()

        guard let window else { return }
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleMenuPress(_:)))
        recognizer.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        recognizer.cancelsTouchesInView = true
        recognizer.delegate = self

        window.addGestureRecognizer(recognizer)
        attachedWindow = window
        self.recognizer = recognizer
    }

    private func detachRecognizer() {
        if let recognizer, let attachedWindow {
            attachedWindow.removeGestureRecognizer(recognizer)
        }
        recognizer = nil
        attachedWindow = nil
    }

    @objc private func handleMenuPress(_ recognizer: UITapGestureRecognizer) {
        guard isActive, recognizer.state == .ended else { return }
        onExit()
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        isActive && window != nil
    }
}

// MARK: - Single column tab menus

/// For You and Live TV share the same native focus and return behavior.
struct TVRootDropdown<ID: Hashable>: View {
    struct Row: Identifiable {
        let id: ID
        let title: LocalizedStringResource
        let symbol: String
        var selected = false
        let action: () -> Void
    }

    let spoken: LocalizedStringResource
    let rows: [Row]
    let entersPanel: Bool
    let focusEntryGeneration: Int
    /// Bumped by the host to repeat an entry claim that did not take.
    var focusEntryRetry = 0
    let onPanelFocusChanged: (Bool) -> Void
    let onClose: () -> Void
    let onExitToContent: () -> Void

    var body: some View {
        if let first = rows.first {
            TVDropdownPanel(
                // The row in use, so Down and Select return to it.
                firstAction: (rows.first(where: \.selected) ?? first).id,
                label: spoken,
                entersPanel: entersPanel,
                focusEntryGeneration: focusEntryGeneration,
                focusEntryRetry: focusEntryRetry,
                onPanelFocusChanged: onPanelFocusChanged,
                landsOnFirstAction: rows.contains(where: \.selected)
            ) { focus in
                ForEach(rows) { row in
                    Button(action: row.action) {
                        HStack(spacing: 14) {
                            Image(systemName: row.symbol)
                                .font(.system(size: 20, weight: .semibold))
                                .frame(width: 30)
                            Text(row.title)
                                .font(.system(size: SiloTheme.Skyline.dropdownRowTextSize, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if row.selected {
                                Image(systemName: "checkmark").font(.system(size: 20, weight: .bold))
                            }
                        }
                    }
                    .buttonStyle(TVDropdownButtonStyle(isDestructive: false))
                    .focused(focus, equals: row.id)
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
                    .modifier(TVDropdownBoundaryMoveHandler(
                        onMoveUp: row.id == rows.first?.id ? onClose : nil,
                        onMoveDown: row.id == rows.last?.id ? onExitToContent : nil
                    ))
                }
            }
        }
    }
}

private struct TVDropdownBoundaryMoveHandler: ViewModifier {
    let onMoveUp: (() -> Void)?
    let onMoveDown: (() -> Void)?

    func body(content: Content) -> some View {
        content.onMoveCommand { direction in
            switch direction {
            case .up:
                onMoveUp?()
            case .down:
                onMoveDown?()
            default:
                break
            }
        }
    }
}

// MARK: - Profile dropdown

private enum TVProfileAction: Hashable {
    case history
    case requests
    case watchParty
    case settings
    /// Switch Profile or Add Profile (`ProfileMenuRow`).
    case profileRow
    case changeAccount
    case signOut
}

/// Anchored profile dropdown panel (§5.8): the same `glass.strong` level-1
/// panel as the cascade, hosted by the shell under the avatar. The shell
/// owns positioning and Menu-to-close; this view owns only its rows and the
/// focus hand-off when the host bumps `focusEntryGeneration`.
struct TVProfileDropdown: View {
    let profileName: String
    let avatar: String?
    /// Server-resolved avatar image URL (`avatar_url`), preferred over the
    /// raw `avatar` ref when present.
    var avatarImageUrl: String? = nil
    /// Display name of the active server, shown under the profile name in
    /// the §5.8 mono header style, with the username when the server has
    /// more than one saved account.
    let serverHost: String?
    /// Whether focus has entered the panel.
    let entersPanel: Bool
    /// Bumped by the host when focus should enter — lands on the first row,
    /// History.
    let focusEntryGeneration: Int
    /// Bumped by the host to repeat an entry claim that did not take.
    var focusEntryRetry = 0
    /// Reports whether any row currently holds focus, so the host can drop
    /// the avatar's focus ring once focus descends (§5.8).
    let onPanelFocusChanged: (Bool) -> Void
    /// Whether the server offers Requests (`RequestsFeatureStore`).
    let showsRequests: Bool
    /// Whether Watch Party is on and the server supports it (`WatchPartyEntry`).
    let showsWatchParty: Bool
    /// Switch Profile, Add Profile, or no row, by the open account's profile
    /// count and limit.
    let profileRow: ProfileMenuRow?
    let onSwitchProfile: () -> Void
    let onAddProfile: () -> Void
    let onHistory: () -> Void
    let onRequests: () -> Void
    let onWatchParty: () -> Void
    let onSettings: () -> Void
    let onChangeAccount: () -> Void
    let onSignOut: () -> Void

    var body: some View {
        TVDropdownPanel(
            firstAction: TVProfileAction.history,
            label: .menuProfileMenuLabel,
            entersPanel: entersPanel,
            focusEntryGeneration: focusEntryGeneration,
            focusEntryRetry: focusEntryRetry,
            onPanelFocusChanged: onPanelFocusChanged
        ) { focus in
            header
            dropdownButton(.menuHistory, systemImage: "clock.fill", action: onHistory)
                .focused(focus, equals: .history)
            if showsRequests {
                dropdownButton(.menuRequests, systemImage: "paperplane.fill", action: onRequests)
                    .focused(focus, equals: .requests)
            }
            if showsWatchParty {
                dropdownButton(
                    WatchPartySession.shared.isEngaged ? .watchPartyMenuReturn : .watchPartyMenuOpen,
                    systemImage: "person.3",
                    action: onWatchParty
                )
                .focused(focus, equals: .watchParty)
            }

            divider

            dropdownButton(.menuSettings, systemImage: "gearshape.fill", action: onSettings)
                .focused(focus, equals: .settings)
            if let profileRow {
                dropdownButton(
                    profileRow.title,
                    systemImage: profileRow.systemImage,
                    action: profileRow == .addProfile ? onAddProfile : onSwitchProfile
                )
                .focused(focus, equals: .profileRow)
            }
            dropdownButton(.menuChangeAccount, systemImage: "person.crop.circle.badge.checkmark", action: onChangeAccount)
                .focused(focus, equals: .changeAccount)
            dropdownButton(.menuSignOut, systemImage: "rectangle.portrait.and.arrow.forward", isDestructive: true, action: onSignOut)
                .focused(focus, equals: .signOut)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ProfileAvatarView(
                avatar: avatar,
                imageUrl: avatarImageUrl,
                name: profileName,
                size: 52,
                backgroundColor: Color.white.opacity(0.16),
                textColor: .white
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(profileName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                if let serverHost, !serverHost.isEmpty {
                    Text(serverHost)
                        .font(.system(size: SiloTheme.Skyline.dropdownHeaderSize))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.siloDivider)
            .frame(height: 1)
            .padding(.horizontal, 12)
    }
}

// MARK: - Dropdown focus and rows

/// Each dropdown owns a separate focus state and the same entry/retry policy.
/// Keep the buttons mounted in preview so a native Down can reach them.
private struct TVDropdownPanel<Action: Hashable, Rows: View>: View {
    let firstAction: Action
    let label: LocalizedStringResource
    let entersPanel: Bool
    let focusEntryGeneration: Int
    let focusEntryRetry: Int
    let onPanelFocusChanged: (Bool) -> Void
    /// tvOS enters at the top row, natively and when it passes over a claim.
    /// Set for a menu whose entry can be another row.
    var landsOnFirstAction = false
    @ViewBuilder let rows: (FocusState<Action?>.Binding) -> Rows

    @FocusState private var focusedAction: Action?
    @State private var lastAppliedEntryGeneration = 0
    /// Identity of the rows; changed to rebuild them for a handed-in entry.
    @State private var rowsIdentity = 0
    /// Identifies the pending repeat claim. Bumped when a newer claim starts
    /// or the menu stops being entered, so a deferred claim cannot land late.
    @State private var reclaimGeneration = 0
    /// The next row to take focus is where tvOS entered, not a move.
    @State private var awaitsLanding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            rows($focusedAction)
        }
        .id(rowsIdentity)
        .padding(SiloTheme.Skyline.dropdownPadding)
        .frame(width: SiloTheme.Skyline.dropdownWidth, alignment: .leading)
        .modifier(TVSkylinePanelChrome())
        .focusSection()
        .modifier(TVDropdownLanding(focus: $focusedAction, action: landsOnFirstAction ? firstAction : nil))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onChange(of: focusEntryGeneration) { _, generation in
            applyEntryGeneration(generation)
        }
        .onChange(of: focusEntryRetry) { _, _ in
            reclaimEntryFocus()
        }
        .onChange(of: focusedAction) { _, newValue in
            onPanelFocusChanged(newValue != nil)
            guard awaitsLanding, newValue != nil else { return }
            awaitsLanding = false
            if newValue != firstAction { focusedAction = firstAction }
        }
        .onChange(of: entersPanel) { _, entered in
            if !entered {
                awaitsLanding = false
                reclaimGeneration += 1
                focusedAction = nil
            }
        }
        .onAppear {
            if entersPanel { applyEntryGeneration(focusEntryGeneration) }
        }
    }

    private func applyEntryGeneration(_ generation: Int) {
        guard entersPanel,
              generation > 0,
              generation != lastAppliedEntryGeneration else { return }
        lastAppliedEntryGeneration = generation
        // Focus that arrived natively is already on a row.
        guard focusedAction == nil else { return }
        // A menu that has only just appeared ignores a focus claim on its
        // existing rows. Rows created in the same update as the claim take it.
        rowsIdentity += 1
        awaitsLanding = landsOnFirstAction
        focusedAction = firstAction
    }

    /// The host found focus still on the tab after handing it in. This state
    /// can read as if the claim had taken, so clear it and claim again a turn
    /// later, on fresh rows.
    private func reclaimEntryFocus() {
        guard entersPanel else { return }
        reclaimGeneration += 1
        let generation = reclaimGeneration
        focusedAction = nil
        DispatchQueue.main.async {
            // Skip if the menu was left, a newer claim started, or focus
            // reached a row in the meantime.
            guard generation == reclaimGeneration, focusedAction == nil else { return }
            rowsIdentity += 1
            focusedAction = firstAction
        }
    }
}

private struct TVDropdownLanding<Action: Hashable>: ViewModifier {
    let focus: FocusState<Action?>.Binding
    let action: Action?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let action {
            content.defaultFocus(focus, action, priority: .userInitiated)
        } else {
            content
        }
    }
}

@MainActor
private func dropdownButton(
    _ title: LocalizedStringResource,
    systemImage: String,
    isDestructive: Bool = false,
    action: @escaping () -> Void
) -> some View {
    Button(action: action) {
        HStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 30)

            Text(title)
                .font(.system(size: SiloTheme.Skyline.dropdownRowTextSize, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 0)
        }
    }
    .buttonStyle(TVDropdownButtonStyle(isDestructive: isDestructive))
}

private struct TVDropdownButtonStyle: ButtonStyle {
    let isDestructive: Bool

    func makeBody(configuration: Configuration) -> some View {
        TVDropdownButtonBody(
            configuration: configuration,
            isDestructive: isDestructive
        )
    }
}

private struct TVDropdownButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isDestructive: Bool

    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        configuration.label
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isFocused ? Color.white : Color.clear)
            )
            .opacity(configuration.isPressed ? 0.75 : 1.0)
            .focusEffectDisabled()
            // Match the cascade: focus feedback follows each press immediately.
            .animation(nil, value: isFocused)
            .animation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration), value: configuration.isPressed)
    }

    private var foregroundColor: Color {
        if isFocused { return .siloBackground }
        if isDestructive { return .red.opacity(0.9) }
        return .white.opacity(0.86)
    }
}
#endif
