enum TVVisibleRootsFocusRearm: Equatable {
    case none
    case topMenu
    case content
}

func tvVisibleRootsFocusRearm(
    menuOwnedFocus: Bool,
    isShowingRoot: Bool,
    selectedRootWasRemoved: Bool
) -> TVVisibleRootsFocusRearm {
    guard isShowingRoot else { return .none }
    if menuOwnedFocus { return .topMenu }
    return selectedRootWasRemoved ? .content : .none
}

#if os(tvOS)
import SwiftUI

enum TVPersonalRootDestination: Hashable {
    case watchlist
    case favorites
    case requests
}

/// The shell page on screen: its tab, a personal page over it, and each
/// library tab's section. Switch Profile keeps it so Back on the picker
/// returns there.
struct TVShellPlace: Equatable {
    let root: TVRootDestination
    let personalRoot: TVPersonalRootDestination?
    let pillSelections: [TVLibraryTabType: TVLibraryPill]
}

/// Carries a page's request to focus the top menu up to the shell: Up at the
/// page's first row while the bar cannot be reached natively. The page holds
/// this instead of a closure over the shell, so a page that skipped a shell
/// update never calls into an outdated copy of the shell.
@Observable
final class TVTopMenuFocusRelay {
    private(set) var request = 0

    func requestFocus() {
        request += 1
    }
}

/// What the entered menu does once focus is back on its bar anchor.
private enum TVPanelReturn {
    /// Up past the first row: the menu stays showing, as when resting on its tab.
    case preview
    /// Menu/Back: the menu closes.
    case close
}

/// Which page sits under the top bar.
private enum TVRootPageContent: Hashable {
    case root(TVRootDestination)
    case personal(TVPersonalRootDestination)
}

/// The page under the top bar.
///
/// The shell's body runs for every menu state change: a preview opening or
/// closing, focus entering a panel, the bar lock releasing. The page views
/// take closures, so SwiftUI could not tell an unchanged page from a changed
/// one and re-rendered every visible row and card on each of those updates.
/// Comparing only the values the page is built from lets them skip it.
private struct TVRootPage: View, Equatable {
    let content: TVRootPageContent
    /// The library a type tab is scoped to; nil for every other page.
    let activeLibrary: Library?
    let selectedPill: TVLibraryPill
    let focusRequest: Int
    let detailReturnFocusRequest: Int
    let menuOwnsFocus: Bool
    let topMenuFocusRelay: TVTopMenuFocusRelay

    static func == (lhs: TVRootPage, rhs: TVRootPage) -> Bool {
        lhs.content == rhs.content
            && lhs.activeLibrary == rhs.activeLibrary
            && lhs.selectedPill == rhs.selectedPill
            && lhs.focusRequest == rhs.focusRequest
            && lhs.detailReturnFocusRequest == rhs.detailReturnFocusRequest
            && lhs.menuOwnsFocus == rhs.menuOwnsFocus
            && lhs.topMenuFocusRelay === rhs.topMenuFocusRelay
    }

    var body: some View {
        let requestTopMenuFocus = { topMenuFocusRelay.requestFocus() }
        switch content {
        case .root(.home):
            HomeView(
                homeFocusRequest: focusRequest,
                detailReturnFocusRequest: detailReturnFocusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .root(.recommendations):
            RecommendationsView(
                focusRequest: focusRequest,
                detailReturnFocusRequest: detailReturnFocusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .root(.libraryType(let type)):
            TVLibraryTypeTabView(
                type: type,
                activeLibrary: activeLibrary,
                selectedPill: selectedPill,
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
            // Re-create the tab body when the type changes so per-type
            // section fetches reset cleanly (pill selection survives in
            // pillSelections).
            .id(type)
        case .root(.calendar):
            CalendarView(
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .root(.liveTV):
            TVLiveTVGuideView(
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .personal(.watchlist):
            WatchlistView(
                showsNavigationTitle: false,
                usesTVTopMenu: true,
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .personal(.favorites):
            FavoritesView(
                showsNavigationTitle: false,
                usesTVTopMenu: true,
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        case .personal(.requests):
            TVRequestsPage(
                mode: .hub,
                focusRequest: focusRequest,
                isTopMenuFocused: menuOwnsFocus,
                onTopMenuFocusRequest: requestTopMenuFocus
            )
        }
    }
}

/// Root tvOS shell. Owns a custom Skyline top bar instead of relying on
/// `TabView(.sidebarAdaptable)`, so content can use horizontal remote
/// navigation without the system sidebar claiming leftward focus.
///
/// Tabs are content-type-first (Skyline §3.1): `Home · Movies · Series ·
/// Music · Audiobooks · For You · Calendar`, where each library-type tab
/// appears only if the profile can see at least one library of that type.
struct TVMainTabView: View {
    @Environment(\.locale) private var locale
    @Bindable var router: AppRouter
    @State private var selectedRoot: TVRootDestination
    /// Watchlist, Favorites, and Requests are root-shell pages rather than
    /// pushed destinations, so the Skyline bar and profile controls remain
    /// present.
    /// The previously selected content root stays underneath and is restored
    /// when the user backs out of the personal page.
    @State private var personalRoot: TVPersonalRootDestination?
    /// Seeded from the startup prefetch so the bar's first frame already
    /// shows the active profile's avatar instead of filling it in late.
    @State private var avatarAuthority = MainTabLibraryAuthority(
        serverId: ServerRegistry.shared.activeServerId, profileId: ServerRegistry.shared.activeProfileId
    )
    private var currentProfile: UserProfile? {
        guard let avatarAuthority, avatarAuthority == currentLibraryAuthority else { return nil }
        return loadedProfile
    }
    @State private var loadedProfile: UserProfile? = {
        guard let profileId = AuthService.shared.profileId,
              let cached: [UserProfile] = ResponseCache.shared.get(CacheKey.profiles) else {
            return nil
        }
        return cached.first(where: { $0.id == profileId })
    }()
    /// Sign Out was chosen in the profile menu and its confirmation is up,
    /// so cancelling it returns focus to the avatar.
    @State private var isConfirmingMenuSignOut = false
    /// Add Profile was chosen in the profile menu and its form is up, so
    /// closing it without a new profile returns focus to the avatar.
    @State private var isAddingProfileFromMenu = false
    @State private var accountDirectory = AccountDirectory.shared
    @State private var librariesStaleSinceBackground = false
    @State private var registry = ServerRegistry.shared
    /// Local, per-profile Audiobooks opt-in for the bar's Audiobooks tab.
    /// Kept here so `.task` can `refresh()` it for the now-known profile.
    @State private var navPrefs = AppNavPreferences.shared
    /// Visible libraries for the active profile; drives which type tabs
    /// exist and which library each type tab scopes to. Seeded from the
    /// startup prefetch so all type tabs are in the bar's first frame —
    /// waiting for `.task` made the library tabs pop in a beat after the
    /// splash lifted.
    private var libraries: [Library] {
        guard let loadedLibraryAuthority, loadedLibraryAuthority == currentLibraryAuthority else { return [] }
        return loadedLibraries
    }
    @State private var loadedLibraries: [Library] =
        ResponseCache.shared.get(CacheKey.userLibraries, as: LibrariesResponse.self)?.libraries ?? []
    @State private var loadedLibraryAuthority: MainTabLibraryAuthority? = {
        let registry = ServerRegistry.shared
        return MainTabLibraryAuthority(
            serverId: registry.activeServerId,
            profileId: registry.activeProfileId
        )
    }()
    /// Per-type pill selection, session-only (§8): it survives tab
    /// switches but cold start always lands on Recommended.
    @State private var pillSelections: [TVLibraryTabType: TVLibraryPill]
    /// Per-type library scope: which single library each multi-library type
    /// is scoped to (§3.1). Seeded from the persisted choice (or the first
    /// library on cold start) via `TVLibraryScopeStore`, and updated +
    /// re-persisted by the cascade selector. Single-library types resolve
    /// trivially and never need an entry.
    @State private var scopeSelections: [TVLibraryTabType: Int] = [:]
    /// The anchored panel currently open from the top bar (cascade or
    /// profile), plus whether focus has descended into it. Owned here so it
    /// renders as a scrimmed overlay over the page (§5.3) — not a pushed
    /// route or full-screen modal.
    @State private var openPanel: TVTopMenuPanel?
    @State private var panelEntersFocus = false
    @State private var panelFocusEntryGeneration = 0
    /// Bumped to make a menu repeat an entry claim that did not take.
    @State private var panelFocusEntryRetry = 0
    @State private var panelHasFocus = false
    /// The entry generation at which the panel itself last reported holding
    /// focus. `panelHasFocus` is set ahead of that, when the shell hands focus
    /// in, so it cannot tell whether the hand-in has landed.
    @State private var panelFocusReportedGeneration = -1
    @State private var panelFocusExitTask: Task<Void, Never>?
    /// Focus is on its way from the entered menu back to its bar anchor, and
    /// what happens to the menu when it lands (`leavePanelForAnchor`).
    @State private var panelReturn: TVPanelReturn?
    /// Identifies one return, so a timer left over from an earlier one cannot
    /// act on a later one.
    @State private var panelReturnGeneration = 0
    @State private var controlReceiver = TVControlReceiver.shared
    /// Bar element to re-focus after Menu-ing out of a panel — its own
    /// anchor, so focus returns to the dwelled tab/avatar (§7).
    @State private var panelReturnFocus: TVTopMenuPanel?
    /// The next bar focus request leaves focus on the element that has it.
    @State private var barRequestKeepsFocus = false
    @State private var isTopMenuFocused = false
    /// The menu-bearing bar element focus rests on, as the bar reports it.
    @State private var barFocusedPanel: TVTopMenuPanel?
    /// The bar element focus is returning to after its menu closed, until it
    /// lands there (`TVTopMenuBar.focusReturnPending`).
    @State private var pendingBarReturn: TVTopMenuPanel?
    @State private var pendingBarReturnGeneration = 0
    /// Content owns focus. The bar stays focusable (see
    /// `isBarLockedForContentHandoff`), so Up reaches it natively.
    @State private var isTopMenuFocusSuppressed = true
    /// Disables the bar while focus is being handed down to content, so the
    /// engine's repair from the resigning tab cannot land back in the bar.
    /// Released after the content's bounded focus claim has had time to land.
    /// Starts locked so launch focus goes to content.
    @State private var isBarLockedForContentHandoff = true
    @State private var barLockGeneration = 0
    /// Disables the bar while the page shows a panel that owns focus
    /// (`TVPagePanelOpenKey`), so Up from the panel's first row stays in the
    /// panel. An explicit bar claim (`focusTopMenuIfVisible`) lifts it.
    @State private var isBarLockedByPagePanel = false
    /// The page's card focus was last on a row below its first
    /// (`TVPageFocusBelowFirstRowKey`).
    @State private var isPageFocusBelowFirstRow = false
    /// True while a route pushed *from the bar* (search, profile/For You
    /// panel items) is on the stack. When the stack pops back to root,
    /// focus returns to the bar — the explicit "next owner" choice
    /// (docs/tvos-focus.md); leaving it to the engine landed on an
    /// arbitrary row card. Card-pushed routes (detail pages) never set this;
    /// their pops emit `detailReturnFocusRequest` so the exact launch row/card
    /// explicitly reclaims focus.
    @State private var barOwnsFocusOnPopToRoot = false
    /// The Siri request the pushed Search screen fills its field from;
    /// Search clears it.
    @State private var siriSearchRequest: AppRouter.SearchRequest?
    @State private var topMenuFocusRequest = 0
    /// The page's Up-at-the-first-row requests for the top menu.
    @State private var topMenuFocusRelay = TVTopMenuFocusRelay()
    /// Bumped by the focus watchdog to drop the bar's `@FocusState` when the
    /// engine has already dropped focus without telling it. Re-suppressing is
    /// not enough: the bar nils on the *transition* into suppression, and the
    /// wedge is observed while suppression is already true.
    @State private var topMenuFocusResetRequest = 0
    /// Active focus hand-down generation. Incremented whenever a root is
    /// selected so the freshly-swapped-in content imperatively claims
    /// focus, instead of relying on `prefersDefaultFocus` (which can lose
    /// to geometric proximity, per CLAUDE.md's "tvOS default focus on
    /// d-pad entry"). Starts at 1 so the initial Home content focuses on
    /// first appear.
    @State private var contentFocusRequest = 1
    /// Card-pushed detail routes return to their exact Skyline owner instead
    /// of relying on NavigationStack's best-effort focus restoration.
    @State private var detailReturnFocusRequest = 0
    /// The library player's cover is on screen, or still closing.
    @State private var isLibraryPlayerUp = false
    @State private var isStandbyCoverUp = false
    /// The card that had the focus went, such as a film that ended, while the
    /// standby screen was up. tvOS then settles on the bar.
    @State private var hasLostCardUnderStandby = false
    @Namespace private var tabContentNamespace
    /// Root scope for the bar and the page. The page is its preferred
    /// default, so focus repairs (a focused card removed by a refresh) go back
    /// to the page instead of to the now-focusable bar.
    @Namespace private var shellFocusNamespace
    @Environment(AudioPlaybackStore.self) private var audioStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The shell builds under the startup splash with input disabled, so its
    /// first-appear focus claim lands on nothing; it claims again at reveal.
    @Environment(\.isStartupSplashVisible) private var isStartupSplashVisible

    private static let panelFocusExitCloseDelayNanoseconds: UInt64 = 80_000_000

    /// Starts on Home, or on the page a cancelled Switch Profile left
    /// (the library tabs wait for the library list before being checked).
    init(router: AppRouter) {
        self.router = router
        let place = router.restoredShellPlace
        _selectedRoot = State(initialValue: place?.root ?? .home)
        _personalRoot = State(initialValue: place?.personalRoot)
        _pillSelections = State(initialValue: place?.pillSelections ?? [:])
    }

    private var shellPlace: TVShellPlace {
        TVShellPlace(root: selectedRoot, personalRoot: personalRoot, pillSelections: pillSelections)
    }

    /// The startup splash and the audiobook player stay above it.
    private var showsStandby: Bool {
        controlReceiver.standbyState != nil && !isStartupSplashVisible && !audioStore.isShowingFullPlayer
    }

    /// Nobody can move the focus of the page or the bar.
    private var isUnderStandby: Bool { showsStandby || isStandbyCoverUp }

    private var filmWaits: Bool { isStartupSplashVisible || LiveTVStore.shared.stream.blocksLibraryPlayer }
    private var channelWaits: Bool { isStartupSplashVisible || isLibraryPlayerUp || audioStore.isShowingFullPlayer }

    /// Nothing but the standby screen keeps a player away. One that still waits
    /// for something else leaves Back to the standby screen.
    private var isPlayerDue: Bool {
        (router.presentedPlayer != nil && !filmWaits) || (LiveTVStore.shared.stream.expanded && !channelWaits)
    }

    private var presentedShell: some View {
        ZStack(alignment: .top) {
            NavigationStack(path: $router.path) {
                rootContent
                    .prefersDefaultFocus(router.path.isEmpty, in: shellFocusNamespace)
                    .onPreferenceChange(TVPagePanelOpenKey.self) { isOpen in
                        isBarLockedByPagePanel = isOpen
                    }
                    .onPreferenceChange(TVPageFocusBelowFirstRowKey.self) { isBelow in
                        isPageFocusBelowFirstRow = isBelow
                    }
                    .navigationDestination(for: Route.self) { route in
                        routeContent(for: route)
                    }
            }

            if router.path.isEmpty {
                TVTopMenuBar(
                    roots: visibleRoots,
                    selectedRoot: selectedRoot,
                    currentProfile: currentProfile,
                    isMenuFocused: $isTopMenuFocused,
                    focusedPanelElement: $barFocusedPanel,
                    isFocusSuppressed: isTopMenuFocusSuppressed,
                    isLockedForContentHandoff: isBarLockedForContentHandoff || isBarLockedByPagePanel || liveTVCoverOpen,
                    focusRequest: topMenuFocusRequest,
                    focusResetRequest: topMenuFocusResetRequest,
                    focusRequestTarget: panelReturnFocus,
                    focusRequestKeepsFocus: barRequestKeepsFocus,
                    focusReturnPending: pendingBarReturn,
                    openPanel: openPanel,
                    panelHasFocus: panelHasFocus,
                    panelEntersFocus: panelEntersFocus,
                    isPanelAnchorLive: isPanelAnchorLive,
                    onSelectRoot: selectRoot(_:),
                    onSearch: { navigateFromBar(.search) },
                    onDwell: handleDwell(_:),
                    onEnterPanel: enterPanelFor,
                    onEnterContent: enterContentFromBar,
                    onProfilePressed: openProfilePanelImmediately,
                    onContentFocusHandoff: recordFocusLeftTopMenu,
                    isCovered: showsStandby,
                    onReturnFromPanel: handleFocusReturnedFromPanel,
                    onExit: personalRoot != nil
                        ? returnFromPersonalRootInMenu
                        : (selectedRoot == .home ? nil : returnToHomeInMenu)
                )
            }

            // `TVStandbyCover` shows it again, with the focus.
            if let standbyState = controlReceiver.standbyState {
                TVControlStandbyView(receiver: controlReceiver, state: standbyState, isPicture: true)
                    .transition(reduceMotion ? .identity : .opacity)
                    .zIndex(20)
            }
        }
        .modifier(TVStandbyCover(isWanted: showsStandby && !isPlayerDue, isUp: $isStandbyCoverUp) {
            if let state = controlReceiver.standbyState {
                TVControlStandbyView(receiver: controlReceiver, state: state)
                    // As the page has it, so that both are in the same place.
                    .ignoresSafeArea(edges: [.top, .horizontal])
            }
        })
        .focusScope(shellFocusNamespace)
        // The anchored cascade / profile panel renders here (not as a ZStack
        // sibling) so its `overlayPreferenceValue` can see the bar's
        // published anchors and position the panel under the right element.
        .overlayPreferenceValue(TVTopMenuAnchorKey.self) { anchors in
            panelOverlay(anchors: anchors)
        }
        // The shared sign-out confirmation (`AccountRemovalConfirmationModifier`)
        // disables the whole screen while it is up; once it is cancelled,
        // focus goes back to the avatar it was opened from.
        .onChange(of: router.pendingRemoval == nil) { _, dismissed in
            guard dismissed, isConfirmingMenuSignOut else { return }
            isConfirmingMenuSignOut = false
            Task { @MainActor in
                await Task.yield()
                focusTopMenuIfVisible(focusing: .profile)
            }
        }
        .onChange(of: router.addProfileRequest == nil) { _, dismissed in
            guard dismissed, isAddingProfileFromMenu else { return }
            isAddingProfileFromMenu = false
            Task { @MainActor in
                await Task.yield()
                focusTopMenuIfVisible(focusing: .profile)
            }
        }
        .ignoresSafeArea(edges: [.top, .horizontal])
        .tint(.siloOnSurface)
        .fullScreenCover(isPresented: Binding(
            get: { audioStore.isShowingFullPlayer },
            set: { if !$0 { audioStore.dismissFullPlayer() } }
        )) {
            AudioFullPlayerView()
        }
        // A phone's Play on TV can arrive under the startup splash; the
        // player waits for it to lift instead of covering it.
        .modifier(TVLibraryPlayerPresentation(
            router: router, waits: filmWaits || isStandbyCoverUp,
            givesWay: LiveTVStore.shared.stream.viewing?.requestID != nil, isUp: $isLibraryPlayerUp
        ) { payload in
            PlayerView(
                contentId: payload.contentId,
                libraryId: payload.libraryId,
                preferredFileId: payload.fileId,
                pinsVersion: payload.pinsVersion,
                preferredAudioTrackIndex: payload.audioTrackIndex,
                preferredSubtitleTrackIndex: payload.subtitleTrackIndex,
                startFromBeginning: payload.startFromBeginning,
                resumePositionOverride: payload.resumePosition,
                prefersLastUsedVersion: payload.prefersLastUsedVersion,
                posterURLHint: payload.posterURL,
                backdropURLHint: payload.backdropURL,
                watchPartyContext: payload.watchPartyContext,
                remoteStart: payload.remoteStart,
                shuffle: payload.shuffle,
                onPlaybackStarted: {
                    guard let returnToContentId = payload.returnToContentId,
                          router.presentedPlayer?.id == payload.id else { return }
                    router.replaceCurrent(with: .itemDetail(contentId: returnToContentId, libraryId: payload.libraryId))
                }
            )
        })
        .modifier(LiveTVStreamPresentation(
            store: .shared,
            waits: channelWaits || isStandbyCoverUp,
            givesWay: router.presentedPlayer?.isPhoneLaunch == true
        ))
        // Outside the presentation modifiers so presented covers (audio
        // player) inherit the router — ErrorView requires it and traps
        // when it's absent.
        .environment(router)
    }

    private var navigationShell: some View {
        presentedShell
        #if DEBUG
        .modifier(AgentShellRequests(open: openForAgent))
        #endif
        .task {
            // Re-read tab-visibility prefs for the now-known profile (the
            // singleton may hold the previous profile's value after a switch).
            navPrefs.refresh()
            // A cold-launch Siri search can be requested before this view
            // exists to observe the change. Open it before the network
            // refresh below so a slow server can't hold it back; a later
            // menu change leaves the pushed Search in place.
            openRequestedSearch()
            controlReceiver.closeAudiobook = { [audioStore] in
                if audioStore.isShowingFullPlayer || audioStore.hasActiveOrPendingPlayback { await audioStore.close() }
            }
            controlReceiver.start(router: router)
        }
        .task(id: currentLibraryAuthority) { await loadCurrentProfile() }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) { notification in
            guard let response = (notification.object as? StartupContentPrefetcher.LibraryUpdate)?.current,
                  let authority = currentLibraryAuthority else { return }
            loadedLibraryAuthority = authority
            loadedLibraries = response.libraries
            ensureSelectedRootIsVisible()
        }
        .task(id: currentLibraryAuthority) {
            await loadLibraries(for: currentLibraryAuthority)
        }
        .onChange(of: closesRequestsRoot, initial: true) { _, close in
            guard close else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration)) {
                personalRoot = nil
            }
            contentFocusRequest += 1
        }
        .onChange(of: router.path.isEmpty) { _, isEmpty in
            // Returning from a pushed route (Search, detail, settings)
            // re-mounts the bar with whatever suppression it had when it
            // unmounted — pushing from the bar leaves it *enabled*, so the
            // engine's post-pop focus restore can land on the last bar
            // element (e.g. the search icon) for a frame before the
            // content-boundary Up handler re-pins the selected tab. Content
            // owns focus after a pop, so re-assert the suppressed invariant;
            // Up from content re-arms the bar explicitly as usual.
            if isEmpty {
                suppressTopMenuFocusForContentHandoff()
                if barOwnsFocusOnPopToRoot {
                    barOwnsFocusOnPopToRoot = false
                    // Deferred one turn: the bar re-mounts in this same
                    // transaction, so a synchronous request bump would be
                    // its *initial* value and onChange(focusRequest) would
                    // never fire.
                    DispatchQueue.main.async {
                        focusTopMenuIfVisible()
                    }
                } else {
                    detailReturnFocusRequest += 1
                }
            }
        }
    }

    var body: some View {
        navigationShell
            .onChange(of: isStartupSplashVisible) { _, isVisible in
                guard !isVisible else { return }
                lockBarForContentHandoff()
                contentFocusRequest += 1
            }
            // The bar starts locked; this schedules the release for a launch that
            // never runs another hand-off (e.g. entering from the profile picker).
            .onAppear {
                lockBarForContentHandoff()
                router.didRestoreShellPlace()
            }
            .onChange(of: liveTVCoverOpen) { wasOpen, open in
                // tvOS can repair focus to the selected tab before the guide
                // restores the playing row. Keep the tab out of that repair.
                if wasOpen && !open && isLiveTVRoot {
                    suppressTopMenuFocusForContentHandoff()
                }
            }
            // The player's Guide button, for a channel opened from another page. A
            // phone's profile on loan goes with its player, and its guide too.
            .onChange(of: LiveTVStore.shared.fullGuideRequests) { _, _ in
                guard !isLiveTVRoot || !router.path.isEmpty, visibleRoots.contains(.liveTV),
                      RemotePlaybackIdentityManager.shared.activeIdentity == nil else { return }
                selectRoot(.liveTV)
            }
            .onChange(of: shellPlace, initial: true) { previous, place in
                if previous.root == .liveTV && place.root != .liveTV {
                    LiveTVStore.shared.leaveTVGuide()
                }
                router.tvShellPlace = place
            }
            // Up reaches the bar natively now, without `focusTopMenuIfVisible`.
            // Record the ownership change so the menu state stays truthful: pages
            // stop entry claims, and Menu/Back and dwell work from the bar.
            .onChange(of: isTopMenuFocused) { _, isFocused in
                guard isFocused, isTopMenuFocusSuppressed else { return }
                if isUnderStandby {
                    hasLostCardUnderStandby = true
                    return
                }
                // Up from a row below the first should have landed on the row
                // above. Reaching the bar means a quick run of presses outran the
                // rows loading above it (#1152): hand focus back to the page,
                // which keeps the bar suppressed.
                if isPageFocusBelowFirstRow, router.path.isEmpty {
                    enterContentFromBar()
                    return
                }
                unlockBar()
                isTopMenuFocusSuppressed = false
            }
            .onChange(of: isUnderStandby) { _, isUnderStandby in
                guard !isUnderStandby, hasLostCardUnderStandby else { return }
                hasLostCardUnderStandby = false
                enterContentFromBar()
            }
            .onChange(of: topMenuFocusRelay.request) { _, _ in
                focusTopMenuIfVisible()
            }
            .onChange(of: barFocusedPanel) { _, focused in
                if focused != nil, focused == pendingBarReturn {
                    pendingBarReturn = nil
                }
            }
            .onChange(of: router.requestedTab) { _, requestedTab in
                guard let requestedTab else { return }
                router.requestedTab = nil

                // tvOS owns a custom root selector rather than MainTabView's
                // AppTab binding. Settings uses this one-shot request so its
                // final Menu/Back exits to Home regardless of the prior root.
                if requestedTab == .home {
                    selectRoot(.home)
                } else if requestedTab == .liveTV, visibleRoots.contains(.liveTV) {
                    selectRoot(.liveTV)
                }
            }
            .onChange(of: router.requestedSearch) { _, _ in
                openRequestedSearch()
            }
            .onChange(of: visibleRoots) { previous, _ in
                reconcileVisibleRootsChange(from: previous)
            }
            .onDisappear {
                controlReceiver.stop()
            }
            .onChange(of: ServerRegistry.shared.activeServerId) {
                controlReceiver.start(router: router)
            }
            .onChange(of: ServerRegistry.shared.activeServer?.displayName) {
                controlReceiver.start(router: router)
            }
            .onChange(of: scenePhase) { _, newPhase in
                // Returning from a suspension can leave the Bonjour listener dead
                // (its state handler nils it out); restart so phones can still
                // find this TV. No-op when the listener is healthy.
                if newPhase == .background { librariesStaleSinceBackground = true }
                guard newPhase == .active else { return }
                controlReceiver.start(router: router)
                // Libraries refresh only on a real return from background, not on
                // an `.inactive` blip such as the TV button's Control Center.
                guard librariesStaleSinceBackground else { return }
                librariesStaleSinceBackground = false
                let authority = currentLibraryAuthority
                Task { await loadLibraries(for: authority) }
            }
            .tvFocusWatchdog(
                isActive: focusWatchdogIsActive,
                onRepair: { attempt in repairLostFocus(attempt: attempt) }
            )
    }

    /// The watchdog's reading is only actionable while this shell's focus graph
    /// is the one on screen. Covers, dialogs, and the standby overlay own (or
    /// legitimately suspend) focus themselves, and a backgrounded scene has no
    /// focused item by definition.
    private var focusWatchdogIsActive: Bool {
        scenePhase == .active
            && !isStartupSplashVisible
            && router.presentedPlayer == nil
            && !liveTVCoverOpen
            && !audioStore.isShowingFullPlayer
            && router.pendingRemoval == nil
            && controlReceiver.standbyState == nil
    }

    /// One nudge per detected focus outage (docs/tvos-focus.md: do not fight
    /// the engine), escalating from the page to the top menu when the first
    /// nudge fails — see `tvFocusRepairAction`.
    ///
    /// `rootContent` blocks hit testing while a panel is open, so an open panel
    /// has to come down first or either hand-down lands on nothing.
    private func repairLostFocus(attempt: Int) {
        // Drop the bar's stale @FocusState first. While it holds a non-nil
        // value, the bar's own focus claim is a no-op write and nothing moves.
        topMenuFocusResetRequest += 1

        switch tvFocusRepairAction(attempt: attempt, isShowingRoot: router.path.isEmpty) {
        case .contentHandoff:
            closePanelForContentHandoff()
            suppressTopMenuFocusForContentHandoff()
            contentFocusRequest += 1
        case .topMenu:
            closePanelForContentHandoff()
            // Stay suppressed across the reset above: while the bar is
            // enabled, its nil-focus path hands focus back to content and
            // would undo this repair before it lands. Un-suppress and claim a
            // turn later, once the reset has committed.
            suppressTopMenuFocusForContentHandoff()
            DispatchQueue.main.async {
                focusTopMenuIfVisible()
            }
        case .engineReresolve:
            TVFocusSystemProbe.requestFocusUpdate()
        }
    }

    private var rootContent: some View {
        ZStack(alignment: .top) {
            Color.siloBackground
                .ignoresSafeArea()

            Group {
                if let personalRoot {
                    rootPage(.personal(personalRoot))
                        .id(personalRoot)
                } else {
                    rootPage(.root(selectedRoot))
                        .id(selectedRoot)
                }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // §4.2 tab content switch: an explicit 200 ms opacity
                // crossfade keyed on the selected root, so the incoming page
                // fades in and the outgoing one fades out in place (it never
                // slides). The crossfade animation is supplied by `selectRoot`;
                // Reduce Motion snaps via the `.identity` transition.
                .transition(reduceMotion ? .identity : .opacity)
                .focusScope(tabContentNamespace)
                // Keep the page from taking remote/pointer events while a
                // menu floats above it, without writing `\.isEnabled` through
                // the whole content subtree. Using `.disabled(openPanel != nil)`
                // here made every visible button/card redraw in its disabled
                // state when a dwell preview opened, which read as a page flash.
                .allowsHitTesting(!isPageBehindMenu)
                .environment(\.isTVPageBehindMenu, isPageBehindMenu)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(edges: [.top, .horizontal])
        .onExitCommand {
            if router.path.isEmpty {
                focusTopMenuIfVisible()
            } else {
                // The root remains mounted behind NavigationStack pushes.
                // Its old no-op top-menu request consumed Back/Menu while the
                // bar was absent, stranding detail pages. On a push, Back owns
                // exactly one stack pop so focus can restore to the launch card.
                router.goBack()
            }
        }
    }

    /// The server answered that requests are unavailable while the Requests
    /// page is the root page. `AppRouter.closeRequestsScreens` closes pushed
    /// Requests pages; this closes the root one once nothing covers it, the
    /// way a pushed Requests page closes when it is back in view.
    private var closesRequestsRoot: Bool {
        personalRoot == .requests
            && router.path.isEmpty
            && RequestsFeatureStore.shared.isKnownUnavailable
    }

    /// The page is out of reach while a menu is showing, and while bar focus
    /// rests on an element that has one. Left reachable there, a Down from a
    /// library tab went to its menu only once the preview had opened; before
    /// that, and after Menu closed the menu, it dropped into the page. The
    /// suppression check lifts the block in the same update as a hand-down,
    /// before the bar has reported losing focus.
    private var isPageBehindMenu: Bool {
        openPanel != nil || (barFocusedPanel != nil && !isTopMenuFocusSuppressed)
    }

    /// The bar and an entered panel both own chrome focus. Native bar-focus
    /// telemetry can be false during those handoffs, so use shell ownership.
    private var menuOwnsFocus: Bool {
        !isTopMenuFocusSuppressed || panelEntersFocus
    }

    /// The page for `content`, skipped by shell updates that leave its inputs
    /// unchanged (`TVRootPage`).
    private func rootPage(_ content: TVRootPageContent) -> some View {
        var activeLibrary: Library?
        var selectedPill = TVLibraryPill.recommended
        if case .root(.libraryType(let type)) = content {
            activeLibrary = self.activeLibrary(for: type)
            selectedPill = pillSelections[type] ?? .recommended
        }
        return TVRootPage(
            content: content,
            activeLibrary: activeLibrary,
            selectedPill: selectedPill,
            focusRequest: contentFocusRequest,
            detailReturnFocusRequest: detailReturnFocusRequest,
            menuOwnsFocus: menuOwnsFocus,
            topMenuFocusRelay: topMenuFocusRelay
        )
        .equatable()
    }

    // MARK: - Anchored panel overlay (§5.3 / §5.8)

    /// The cascade selector or profile menu, rendered as a scrimmed overlay
    /// anchored under its bar element. This is the whole point of Skyline:
    /// scope/profile changes happen in an anchored dropdown over the page,
    /// never a full-screen takeover, and inside the single shared
    /// `NavigationStack`.
    ///
    /// The bar publishes each panel-bearing element's bounds via
    /// `TVTopMenuAnchorKey`; this overlay resolves the open panel's anchor
    /// with the geometry proxy and positions the panel under it (§5.3
    /// "centered under the tab"; §5.8 "under the avatar", right-aligned).
    @ViewBuilder
    private func panelOverlay(anchors: [TVTopMenuPanel: Anchor<CGRect>]) -> some View {
        if router.path.isEmpty {
            GeometryReader { proxy in
                // No page scrim: the menu floats over the page on its own
                // layered shadow (`TVSkylinePanelChrome`) instead of darkening
                // everything behind it. Page hit testing is still blocked
                // while the panel is visible, so nothing behind it is
                // reachable without pushing `\.isEnabled` through the page.
                ZStack(alignment: .topLeading) {
                    ForEach(persistentPanels, id: \.self) { panel in
                        anchoredPanel(panel, anchors: anchors, proxy: proxy)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            .ignoresSafeArea()
        }
    }

    /// Panels stay mounted while the top bar is visible so hover-open/close
    /// does not insert or remove a focus subtree. tvOS was dropping bar focus
    /// every time the cascade overlay appeared, even when its rows were
    /// passive labels.
    private var persistentPanels: [TVTopMenuPanel] {
        var panels = visibleRoots.compactMap(\.panel)
        panels.append(.profile)
        return panels
    }

    private func panelIntrinsicWidth(for panel: TVTopMenuPanel) -> CGFloat {
        switch panel {
        case .profile, .root(.recommendations):
            return SiloTheme.Skyline.dropdownWidth
        case .root:
            return SiloTheme.Skyline.dropdownWidth
                + SiloTheme.Skyline.flyoutGap
                + SiloTheme.Skyline.flyoutWidth
        }
    }

    private func anchoredPanel(
        _ panel: TVTopMenuPanel,
        anchors: [TVTopMenuPanel: Anchor<CGRect>],
        proxy: GeometryProxy
    ) -> some View {
        let leading = panelLeadingInset(
            panel: panel,
            anchors: anchors,
            proxy: proxy
        )
        let anchorX = panelTransitionAnchorX(
            panel: panel,
            anchors: anchors,
            proxy: proxy,
            leading: leading
        )
        let isActive = openPanel == panel

        return panelBody(for: panel, isActive: isActive)
            .padding(.leading, leading)
            .padding(.top, SiloTheme.Skyline.dropdownTopInset)
            .opacity(isActive ? 1 : 0)
            .scaleEffect(
                reduceMotion || isActive ? 1 : SiloTheme.Skyline.cascadeOpenScale,
                anchor: UnitPoint(x: anchorX, y: 0)
            )
            .allowsHitTesting(isActive)
            // A closed panel stays mounted but invisible. Left enabled, the
            // focus engine treats the page controls under it as covered and
            // skips them, such as the top rows of a library's Sort panel.
            .disabled(!isActive)
            .accessibilityHidden(!isActive)
            .animation(
                reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.topMenuPanelOpenDuration),
                value: isActive
            )
            .onExitCommand { leavePanelForAnchor(closing: true) }
    }

    /// Leading inset that places the panel under its anchor. Library
    /// cascades center their level-1 column (width 460) under the tab;
    /// the profile panel right-aligns to `safeArea.x`. Both clamp inside the
    /// safe area so nothing clips.
    private func panelLeadingInset(
        panel: TVTopMenuPanel,
        anchors: [TVTopMenuPanel: Anchor<CGRect>],
        proxy: GeometryProxy
    ) -> CGFloat {
        let safe = SiloTheme.Skyline.safeAreaX
        let level1Width = SiloTheme.Skyline.dropdownWidth
        let screenWidth = proxy.size.width

        switch panel {
        case .profile:
            // Right-aligned to safeArea.x (§5.8).
            return max(safe, screenWidth - safe - level1Width)
        case .root:
            guard let anchor = anchors[panel] else {
                // Anchor not published yet — fall back to the safe-area edge.
                return safe
            }
            let rect = proxy[anchor]
            let centered = rect.midX - level1Width / 2
            // The two-level cascade extends level1 + gap + flyout to the
            // right; keep the whole thing on screen while preferring to
            // center level-1 under the tab.
            let maxLeading = max(safe, screenWidth - safe - panelIntrinsicWidth(for: panel))
            return min(max(centered, safe), maxLeading)
        }
    }

    /// Horizontal origin (0…1) for the open scale animation, so the panel
    /// scales up from under its anchor rather than from its own center.
    private func panelTransitionAnchorX(
        panel: TVTopMenuPanel,
        anchors: [TVTopMenuPanel: Anchor<CGRect>],
        proxy: GeometryProxy,
        leading: CGFloat
    ) -> CGFloat {
        guard let anchor = anchors[panel] else { return 0.5 }
        let rect = proxy[anchor]
        let level1Width = SiloTheme.Skyline.dropdownWidth
        let originInPanel = rect.midX - leading
        return min(max(originInPanel / level1Width, 0), 1)
    }

    @ViewBuilder
    private func panelBody(for panel: TVTopMenuPanel, isActive: Bool) -> some View {
        switch panel {
        case .root(let root):
            switch root {
            case .libraryType(let type):
                cascadePanel(for: type, isActive: isActive)
            case .recommendations:
                forYouPanel(isActive: isActive)
            case .home, .calendar, .liveTV:
                EmptyView()
            }
        case .profile:
            profilePanel(isActive: isActive)
        }
    }

    private func cascadePanel(for type: TVLibraryTabType, isActive: Bool) -> some View {
        let available = libraries(of: type)
        return TVCascadeSelector(
            type: type,
            libraries: available,
            currentScopeId: activeLibrary(for: type, in: available)?.id,
            entersPanel: isActive && panelEntersFocus,
            acceptsFocus: isActive,
            focusEntryGeneration: panelFocusEntryGeneration,
            focusEntryRetry: panelFocusEntryRetry,
            onCommitLibrary: { commitScope(type: type, library: $0, pill: nil) },
            onCommitSection: { commitScope(type: type, library: $0, pill: $1) },
            onPreviewLibrary: { prefetchLibrarySectionsIfNeeded($0) },
            onClose: { leavePanelForAnchor(closing: false) },
            onPanelFocusChanged: { handlePanelFocusChanged($0) },
            onExitToContent: { exitPanelToContent() }
        )
    }

    private enum ForYouAction { case watchlist, favorites, recommendations }

    private func forYouPanel(isActive: Bool) -> some View {
        TVRootDropdown<ForYouAction>(
            spoken: .menuForYouSpoken,
            rows: [
                .init(id: .watchlist, title: .menuWatchlist, symbol: "bookmark.fill") {
                    closePanel(then: { navigateFromBar(.watchlist) })
                },
                .init(id: .favorites, title: .menuFavorites, symbol: "heart.fill") {
                    closePanel(then: { navigateFromBar(.favorites) })
                },
                .init(id: .recommendations, title: .forYouRecommendations, symbol: "sparkles") {
                    selectRoot(.recommendations)
                }
            ],
            entersPanel: isActive && panelEntersFocus,
            focusEntryGeneration: panelFocusEntryGeneration,
            focusEntryRetry: panelFocusEntryRetry,
            onPanelFocusChanged: handlePanelFocusChanged,
            onClose: { leavePanelForAnchor(closing: false) },
            onExitToContent: exitPanelToContent
        )
    }

    private var isLiveTVRoot: Bool {
        selectedRoot == .liveTV && personalRoot == nil
    }

    private var liveTVCoverOpen: Bool {
        LiveTVStore.shared.stream.expanded || (isLiveTVRoot && LiveTVStore.shared.tvPanel == .search)
    }

    private func profilePanel(isActive: Bool) -> some View {
        TVProfileDropdown(
            profileName: currentProfile?.name ?? AppLanguage.string(.topBarProfileFallback),
            avatar: currentProfile?.avatarEmoji,
            avatarImageUrl: currentProfile?.avatarImageUrl,
            serverHost: profileMenuServerLine,
            entersPanel: isActive && panelEntersFocus,
            focusEntryGeneration: panelFocusEntryGeneration,
            focusEntryRetry: panelFocusEntryRetry,
            onPanelFocusChanged: { handlePanelFocusChanged($0) },
            showsRequests: RequestsFeatureStore.shared.showsEntry,
            showsWatchParty: WatchPartyEntry.showsMenuEntry,
            profileRow: profileMenuRow,
            onSwitchProfile: { closePanel(then: router.switchProfile) },
            onAddProfile: {
                closePanel(then: {
                    isAddingProfileFromMenu = true
                    router.beginAddProfile()
                })
            },
            onHistory: { closePanel(then: { navigateFromBar(.history) }) },
            onRequests: { closePanel(then: { navigateFromBar(.requestsHub) }) },
            onWatchParty: { closePanel(then: { navigateFromBar(.watchParty) }) },
            onSettings: { closePanel(then: { navigateFromBar(.settings) }) },
            onChangeAccount: { closePanel(then: showChangeAccount) },
            onSignOut: {
                closePanel(then: {
                    isConfirmingMenuSignOut = true
                    router.signOutAndReset()
                })
            }
        )
        // Profiles added or removed elsewhere change the profile row. A
        // phone's remote playback lists its own profile, not the account's.
        .task(id: isActive) {
            guard isActive, RemotePlaybackIdentityManager.shared.activeIdentity == nil else { return }
            async let profiles = StartupContentPrefetcher.fetchProfiles()
            if WatchPartyEntry.isEnabled, !WatchPartyEntry.isAvailable,
               await HTTPClient.shared.waitForRequestDispatchOpen() {
                await WatchPartySession.shared.refreshSupportIfNeeded()
            }
            _ = try? await profiles
        }
    }

    /// Switch Profile, Add Profile, or no row (spec §4.3). A phone's remote
    /// playback borrows this TV's identity; its session can neither switch
    /// nor add a profile, so the row is hidden while it lasts.
    private var profileMenuRow: ProfileMenuRow? {
        ProfileMenuRow.row(
            for: accountDirectory.openAccount,
            isHandoffSession: RemotePlaybackIdentityManager.shared.activeIdentity != nil
        )
    }

    /// "server", or "server · username" when the server has more than one
    /// saved account (spec §4.3).
    private var profileMenuServerLine: String? {
        guard let server = registry.activeServer else { return nil }
        guard accountDirectory.accounts(onServer: server.id).count > 1,
              let selected = AccountScope.localAccountId(onServer: server.id),
              let username = accountDirectory.account(selected)?.username else { return server.displayName }
        return "\(server.displayName) · \(username)"
    }

    // MARK: - Panel control (§5.3 / §5.8)

    /// Open (or switch) the anchored panel as a passive preview after dwell.
    /// Focus intentionally stays on the bar element so left/right navigation
    /// can continue across library tabs. D-pad-down or profile press uses
    /// `openPanelAndEnter` to move focus into the rows.
    private func handleDwell(_ panel: TVTopMenuPanel?) {
        guard let panel else {
            closePanel()
            return
        }
        openPanelPreview(panel)
    }

    /// Open (or switch to) an anchored panel as a passive preview: it fades
    /// in below the bar but focus stays on the tab/avatar. This is the dwell
    /// (focus-rest) path — opening on a *settled* focus, with no in-flight
    /// move command, is what lets the tab keep its focus ring without a focus
    /// escape. D-pad-down instead uses `openPanelAndEnter`, which claims a
    /// panel row so the move has a destination.
    private func openPanelPreview(_ panel: TVTopMenuPanel) {
        guard panel != openPanel else { return }

        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        panelEntersFocus = false
        panelHasFocus = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeScrimDuration)) {
            openPanel = panel
        }
    }

    /// A deliberate **press** on the avatar (§5.8) opens the profile menu
    /// and moves focus straight into it.
    private func openProfilePanelImmediately() {
        if openPanel != .profile {
            openPanelAndEnter(.profile)
            return
        }
        enterOpenPanel()
    }

    /// Manually refresh panel row focus, used when d-pad-down arrives while
    /// the matching panel is already open.
    private func enterOpenPanel() {
        guard openPanel != nil, !panelEntersFocus else { return }
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        panelReturn = nil
        panelEntersFocus = true
        panelHasFocus = true
        panelFocusEntryGeneration += 1
        confirmPanelEntry(generation: panelFocusEntryGeneration)
    }

    /// Only the menu can confirm that a row took focus. Losing focus on
    /// the tab is not enough: on a quick reopen tvOS can pick a control
    /// underneath the menu instead.
    private func confirmPanelEntry(generation: Int) {
        Task { @MainActor in
            for attempt in 0..<5 {
                try? await Task.sleep(for: .milliseconds(60))
                guard panelEntersFocus, openPanel != nil, panelReturn == nil,
                      panelFocusEntryGeneration == generation,
                      panelFocusReportedGeneration != generation else { return }
                if attempt < 4 {
                    panelFocusEntryRetry += 1
                } else {
                    leavePanelForAnchor(closing: true)
                }
            }
        }
    }

    /// Route a d-pad-down on a panel-bearing bar element (§5.3): open its
    /// panel if it isn't already, then move focus into it. The bar no longer
    /// toggles the down handler on `openPanel`, so this can't run while the
    /// focused tab is being rebuilt.
    private func enterPanelFor(_ panel: TVTopMenuPanel) {
        // A d-pad-down is a focus *move* — the engine must send focus
        // somewhere. So down opens the panel (if a dwell hasn't already) AND
        // hands focus into a row in one motion: claiming a panel row via
        // @FocusState gives the move a destination, which stops focus from
        // escaping down into the page content behind it (which is still Home
        // — focusing a tab doesn't switch the page). The bar's
        // `!panelHasFocus` release-guard keeps the tab's focus from emptying
        // out mid-handoff, so this lands cleanly with no Home flash.
        if openPanel != panel {
            openPanelAndEnter(panel)
            return
        }
        enterOpenPanel()
    }

    /// Open an anchored panel and hand focus into it. This is reserved for
    /// explicit entry gestures, not dwell, so hover-open menus never trap
    /// horizontal tab navigation.
    private func openPanelAndEnter(_ panel: TVTopMenuPanel) {
        // Show the panel first and enter it a turn later. A closed panel is
        // disabled, and a focus claim made in the update that enables it is
        // dropped: the bar had already gone inert, so nothing held focus and
        // the next Menu press left the app.
        openPanelPreview(panel)
        DispatchQueue.main.async {
            guard openPanel == panel, !panelEntersFocus else { return }
            enterOpenPanel()
        }
    }

    /// Close the panel without changing scope (Menu/Back, scrim tap, or
    /// focus leaving the bar), optionally running a follow-up action (a
    /// profile-row selection navigates after the panel tears down).
    private func closePanel(then action: (() -> Void)? = nil) {
        guard let panel = openPanel else {
            action?()
            return
        }
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        let wasFocused = panelHasFocus
        withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeScrimDuration)) {
            openPanel = nil
        }
        panelEntersFocus = false
        panelHasFocus = false

        // Restore the panel's tab/avatar before the action so a route push
        // can take focus and dismissing a confirmation returns to the bar.
        if wasFocused {
            expectBarReturn(to: panel)
            focusTopMenuIfVisible(focusing: panel)
        }
        action?()
    }

    /// The entered menu's own bar element stays focusable for the dropdowns,
    /// whose rows are real focus targets: Up from the first row then reaches
    /// it natively, by a click or a swipe. It goes live only once a row has
    /// reported focus: while the shell is still handing focus in, an inert
    /// anchor is what makes the engine move off the tab, and a live one kept
    /// focus there with the menu open and no row highlighted. The library
    /// cascade is one composite focus item, so a live anchor above it would
    /// take every Up press; its anchor goes live only for the return itself.
    private var isPanelAnchorLive: Bool {
        guard panelEntersFocus, let openPanel else { return false }
        if panelReturn != nil { return true }
        switch openPanel {
        case .profile, .root(.recommendations):
            return panelFocusReportedGeneration == panelFocusEntryGeneration
        case .root:
            return false
        }
    }

    /// Leave the entered menu for its bar anchor: Up past the first row keeps
    /// the menu showing as a preview, Menu/Back closes it. Focus moves from
    /// the menu straight to the anchor while both are live, so the engine has
    /// no repair to make and no wrong tab to stop on. The menu changes state
    /// only once focus has landed (`handleFocusReturnedFromPanel`).
    private func leavePanelForAnchor(closing: Bool) {
        guard let panel = openPanel, panelEntersFocus else {
            if closing { closePanel() }
            return
        }
        if closing || panelReturn == nil {
            panelReturn = closing ? .close : .preview
        }
        panelReturnFocus = panel
        panelReturnGeneration += 1
        let generation = panelReturnGeneration
        // The anchor goes live in this update; ask for focus once that has
        // committed.
        DispatchQueue.main.async {
            guard generation == panelReturnGeneration,
                  openPanel == panel, panelEntersFocus, panelReturn != nil else { return }
            topMenuFocusRequest += 1
        }
        // A return that never lands falls back to closing the menu the old
        // way, so the remote cannot be left inside a menu it tried to leave.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard generation == panelReturnGeneration,
                  openPanel == panel, panelEntersFocus, panelReturn != nil else { return }
            panelReturn = nil
            closePanel()
        }
    }

    /// Focus landed on the entered menu's anchor.
    private func handleFocusReturnedFromPanel() {
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        if panelReturn == .close {
            withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeScrimDuration)) {
                openPanel = nil
            }
        }
        panelReturn = nil
        panelEntersFocus = false
        panelHasFocus = false
    }

    /// Hold the bar's focus highlight for `panel`'s element until focus lands
    /// on it. The limit keeps a return that never lands from hiding where
    /// focus really is.
    private func expectBarReturn(to panel: TVTopMenuPanel) {
        pendingBarReturn = panel
        pendingBarReturnGeneration += 1
        let generation = pendingBarReturnGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            if generation == pendingBarReturnGeneration, pendingBarReturn == panel {
                pendingBarReturn = nil
            }
        }
    }

    /// If d-pad down escapes past the last row in an open dropdown, tvOS may
    /// move focus into the page content behind it. That is a valid focus
    /// destination, but the floating menu should leave with the panel focus.
    private func handlePanelFocusChanged(_ hasFocus: Bool) {
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil

        if hasFocus {
            panelHasFocus = true
            // Down from the tab reached a previewed menu natively. Enter it,
            // so the bar goes inert and the entry row takes the highlight.
            if openPanel != nil, !panelEntersFocus {
                enterOpenPanel()
            }
            panelFocusReportedGeneration = panelFocusEntryGeneration
            return
        }
        // The standby screen took it, and gives it back.
        guard !showsStandby else { return }

        let hadPanelFocus = panelHasFocus
        panelHasFocus = false

        guard hadPanelFocus, openPanel != nil, panelEntersFocus else { return }

        panelFocusExitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.panelFocusExitCloseDelayNanoseconds)
            guard !Task.isCancelled else { return }
            guard openPanel != nil, panelEntersFocus, !panelHasFocus, !isTopMenuFocused else { return }
            closePanelForContentHandoff()
        }
    }

    private func closePanelForContentHandoff() {
        guard openPanel != nil else { return }
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeScrimDuration)) {
            openPanel = nil
        }
        panelEntersFocus = false
        panelHasFocus = false
        suppressTopMenuFocusForContentHandoff()
    }

    /// D-pad down on a bar element with no panel (Home, Calendar, Search).
    /// Without this the engine resolves Down geometrically and lands on the
    /// card under the centered tab, so the entry point drifts with which tab
    /// is focused. Use the same explicit hand-down `selectRoot` uses, which
    /// every root page resolves to its first (left-most) item.
    private func enterContentFromBar() {
        guard router.path.isEmpty else { return }
        closePanelForContentHandoff()
        suppressTopMenuFocusForContentHandoff()
        // The current content stays mounted here (same `.id`), so this has
        // the reselect shape from `selectRoot`: a synchronous bump lands the
        // row's focus claim in the same transaction as the bar's disable +
        // focus teardown, and the engine's repair from the resigning tab
        // wins, stranding focus in the menu. Defer one turn so the claim
        // applies after the bar has fully resigned.
        DispatchQueue.main.async {
            contentFocusRequest += 1
        }
    }

    /// D-pad down past the last cascade row leaves the menu for the page
    /// content (§5.3). Tear the panel down, relinquish the bar's focus, and
    /// actively push focus into the swapped-in content — the same hand-down
    /// `selectRoot` uses, so a later Up press returns to the bar normally.
    /// Without the explicit `contentFocusRequest` bump the remote would strand:
    /// the panel closes but nothing claims focus.
    private func exitPanelToContent() {
        closePanelForContentHandoff()
        contentFocusRequest += 1
    }

    private func prefetchLibrarySectionsIfNeeded(_ library: Library) {
        if TVLibraryTabType.series.matches(library) {
            // This joins the same single-flight section request as the panel
            // preview, then primes one Series hero. Repeated focus visits are
            // cache-only and never fan out across the whole rail.
            StartupContentPrefetcher.prefetchTVSeriesLanding(libraryId: library.id)
            return
        }
        let cached: SectionsResponse? = ResponseCache.shared.get(
            CacheKey.librarySections(library.id)
        )
        guard cached == nil else { return }
        StartupContentPrefetcher.prefetchLibrarySections(libraryId: library.id)
    }

    /// Commit a cascade selection (§5.3, §F): set + persist the tab scope,
    /// preselect the pill (Recommended for a library-row press; the chosen
    /// section for a flyout-row press), select the tab, and tear the panel
    /// down. The page swaps in place via the scope/pill change + the
    /// existing `.id(activeLibrary.id)` crossfade.
    private func commitScope(type: TVLibraryTabType, library: Library, pill: TVLibraryPill?) {
        panelFocusExitTask?.cancel()
        panelFocusExitTask = nil
        scopeSelections[type] = library.id
        TVLibraryScopeStore.shared.setSelectedLibraryId(library.id, for: type)
        pillSelections[type] = pill ?? .recommended

        // Tear down the panel first, then select the tab + hand focus to the
        // swapped-in content. Selecting the root bumps contentFocusRequest,
        // which the new page consumes as its entry generation.
        withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.Skyline.cascadeScrimDuration)) {
            openPanel = nil
        }
        panelEntersFocus = false
        panelHasFocus = false
        selectRoot(.libraryType(type))
    }

    // MARK: - Tab derivation

    /// The bar's content tabs. Search and Profile sit outside this list, and
    /// Requests lives in the profile menu.
    private var visibleRoots: [TVRootDestination] {
        TVRootDestination.visibleRoots(
            libraries: libraries,
            showAudiobooks: navPrefs.showAudiobooks,
            liveTVEnabled: LiveTVFeatureStore.shared.isEnabled
        )
    }

    private func libraries(of type: TVLibraryTabType) -> [Library] {
        libraries
            .filter { type.matches($0) }
            .sorted {
                ($0.sortOrder ?? Int.max, $0.id) < ($1.sortOrder ?? Int.max, $1.id)
            }
    }

    /// The library a type tab is currently scoped to (§3.1): the in-session
    /// selection if it still exists, else the persisted choice, else the
    /// first library by sort order (cold start). Returns `nil` only when the
    /// type has no visible libraries.
    private func activeLibrary(for type: TVLibraryTabType) -> Library? {
        activeLibrary(for: type, in: libraries(of: type))
    }

    private func activeLibrary(for type: TVLibraryTabType, in available: [Library]) -> Library? {
        if let selectedId = scopeSelections[type],
           let match = available.first(where: { $0.id == selectedId }) {
            return match
        }
        return TVLibraryScopeStore.shared.resolvedLibrary(for: type, in: available)
    }

    private var currentLibraryAuthority: MainTabLibraryAuthority? {
        MainTabLibraryAuthority(
            serverId: registry.activeServerId,
            profileId: registry.activeProfileId
        )
    }

    private func loadLibraries(for authority: MainTabLibraryAuthority?) async {
        if loadedLibraryAuthority != authority {
            loadedLibraryAuthority = authority
            loadedLibraries = []
            scopeSelections = [:]
            pillSelections = [:]
            ensureSelectedRootIsVisible()
        }
        guard let authority else { return }

        if libraries.isEmpty,
           let cached: LibrariesResponse = ResponseCache.shared.get(CacheKey.userLibraries) {
            loadedLibraries = cached.libraries
            ensureSelectedRootIsVisible()
            prefetchActiveSeriesLanding()
        }

        do {
            let response = try await StartupContentPrefetcher.fetchUserLibraries()
            guard !Task.isCancelled, currentLibraryAuthority == authority else { return }
            loadedLibraryAuthority = authority
            loadedLibraries = response.libraries
            ensureSelectedRootIsVisible()
            prefetchActiveSeriesLanding()
        } catch {
            // Keep whatever tabs we already have (cached or none) — Home
            // and Calendar always stay reachable, so a transient failure
            // never strands the user. A page restored after Switch Profile
            // may be a library tab that isn't in the bar yet.
            ensureSelectedRootIsVisible()
        }
    }

    /// Backstop the launch prefetch with the shell's authoritative in-session
    /// scope. This covers a changed Series-library selection without making
    /// any other tab wait for the warmup.
    private func prefetchActiveSeriesLanding() {
        guard let library = activeLibrary(for: .series) else { return }
        StartupContentPrefetcher.prefetchTVSeriesLanding(libraryId: library.id)
    }

    /// The selected root can stop being visible — a library refresh removes
    /// its type (e.g. profile permissions changed), or the user turns off
    /// Show Audiobooks. Snap back to Home rather than leaving a tab-less content
    /// view on screen. Home is always injected into `visibleRoots`, so this
    /// never strands the user.
    private func ensureSelectedRootIsVisible(requestContentFocus: Bool = true) {
        if !visibleRoots.contains(selectedRoot) {
            selectedRoot = .home
            if requestContentFocus {
                contentFocusRequest += 1
            }
        }
    }

    /// A library refresh can remove the bar button that currently owns focus
    /// even when the selected page remains visible. Capture the owner before
    /// closing any panel, then explicitly re-arm that same focus zone after the
    /// graph changes so tvOS never has to repair from an ownerless state.
    /// Bar focus stays on its button while that button is still there.
    private func reconcileVisibleRootsChange(from previous: [TVRootDestination]) {
        let menuOwnedFocus = !isTopMenuFocusSuppressed || panelEntersFocus
        let isShowingRoot = router.path.isEmpty
        // A personal page covers its tab, so it keeps focus when the tab goes.
        let selectedRootWasRemoved = personalRoot == nil && !visibleRoots.contains(selectedRoot)
        let focusRearm = tvVisibleRootsFocusRearm(
            menuOwnedFocus: menuOwnedFocus,
            isShowingRoot: isShowingRoot,
            selectedRootWasRemoved: selectedRootWasRemoved
        )

        ensureSelectedRootIsVisible(requestContentFocus: false)
        // Live has no menu and changes no library, so an open menu stays.
        if openPanel != nil, Set(previous).symmetricDifference(visibleRoots) == [.liveTV] { return }
        closePanel()

        switch focusRearm {
        case .none:
            break
        case .topMenu:
            focusTopMenuIfVisible(keepingBarFocus: true)
        case .content:
            suppressTopMenuFocusForContentHandoff()
            contentFocusRequest += 1
        }
    }

    // MARK: - Root selection & focus

    private func selectRoot(_ root: TVRootDestination) {
        let isReselect = root == selectedRoot
        router.popToRoot()

        suppressTopMenuFocusForContentHandoff()
        // Selecting a root closes any open dropdown. Pressing a library tab
        // while its cascade preview is open should navigate to that library
        // *and* dismiss the panel: leaving `openPanel` set orphans the dropdown
        // on screen over the new page, and page hit testing remains blocked
        // while a panel is open, so the content focus hand-off below lands on
        // nothing, stranding the remote. Clearing it here is the single fix
        // for both.
        // Tab content switches crossfade over 200 ms (§4.2); the outgoing
        // view never owns focus here because selection happens from the bar.
        // Reduce Motion snaps (the `.identity` transition + nil animation).
        withAnimation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration)) {
            selectedRoot = root
            personalRoot = nil
            openPanel = nil
        }
        panelEntersFocus = false
        panelHasFocus = false
        // Push focus into whichever root content is swapping in. Suppressing
        // the menu relinquishes its focus (TVTopMenuBar.onChange(isFocusSuppressed)),
        // so without an active hand-down the new content never claims focus and
        // the remote goes dead until the user blindly swipes.
        if isReselect {
            // Re-selecting the current tab keeps the content view alive (same
            // `.id`), so a synchronous bump lands the row's focus claim in the
            // same transaction as the bar's disable + focus teardown — and the
            // engine's repair from the resigning tab button wins, leaving focus
            // stranded in the menu. Defer one turn so the first card's claim is
            // applied after the bar has fully resigned; a fresh tab doesn't need
            // this because its content mounts a render later and claims in
            // onAppear anyway.
            DispatchQueue.main.async {
                contentFocusRequest += 1
            }
        } else {
            contentFocusRequest += 1
        }
    }

    /// Re-arm the top bar's focus. `focusing` overrides which element the
    /// bar lands on (used by panel-close to return to the panel's anchor,
    /// §7); the default `nil` falls back to the selected tab. Always written
    /// so a prior override can't leak into a later content-exit call.
    /// `keepingBarFocus` leaves focus on a bar element that already has it.
    private func focusTopMenuIfVisible(focusing target: TVTopMenuPanel? = nil, keepingBarFocus: Bool = false) {
        // The custom top menu only exists on root pages. Pushed detail,
        // player, and settings routes should keep normal navigation-stack
        // back behavior instead of being intercepted by the root shell.
        guard router.path.isEmpty else { return }

        panelReturnFocus = target
        barRequestKeepsFocus = keepingBarFocus
        unlockBar()
        // An open page panel blocks only native moves into the bar. The
        // watchdog's last-resort repair and a pop back from a Siri search
        // still need the bar, so an explicit claim lifts that lock too, until
        // the panel closes.
        isBarLockedByPagePanel = false
        // Claim ownership before the bar's @FocusState lands so content
        // hand-down tokens cannot briefly re-focus rows during an Up return.
        isTopMenuFocused = true

        withAnimation(reduceMotion ? nil : SiloTheme.springAnimation) {
            isTopMenuFocusSuppressed = false
        }
        // Let the bar's enabled state commit before asking its @FocusState to
        // claim the selected tab. A swipe-up move can arrive in the same
        // transaction that unsuppresses the bar; writing both together made
        // tvOS occasionally reject the claim, forcing another swipe or Back.
        DispatchQueue.main.async {
            guard router.path.isEmpty,
                  isTopMenuFocused,
                  !isTopMenuFocusSuppressed else { return }
            topMenuFocusRequest += 1
        }
    }

    private func returnToHomeInMenu() {
        selectedRoot = .home
        panelReturnFocus = nil
        barRequestKeepsFocus = false
        unlockBar()
        withAnimation(reduceMotion ? nil : SiloTheme.springAnimation) {
            // Un-suppress before requesting focus: requestMenuFocus drops the
            // request while the menu is suppressed, which could leave the
            // Home button unfocused after the exit-to-home gesture.
            isTopMenuFocusSuppressed = false
            topMenuFocusRequest += 1
        }
    }

    private func returnFromPersonalRootInMenu() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration)) {
            personalRoot = nil
        }
    }

    private func suppressTopMenuFocusForContentHandoff() {
        pendingBarReturn = nil
        isTopMenuFocused = false
        isTopMenuFocusSuppressed = true
        lockBarForContentHandoff()
    }

    /// The bar lost focus without the shell handing it anywhere: a native Down
    /// from a tab into the page, or the engine dropping the bar's focus.
    private func recordFocusLeftTopMenu() {
        guard TVFocusSystemProbe.focusedItem() != nil else {
            // Nothing holds focus, so the engine still has a repair to make,
            // and it must not land back in the bar.
            suppressTopMenuFocusForContentHandoff()
            return
        }
        // The move already landed, so there is no hand-down for the bar to
        // interrupt. Locking the bar here kept an immediate Up from reaching
        // it natively for 800 ms; a swipe has no other route to the bar.
        isTopMenuFocused = false
        isTopMenuFocusSuppressed = true
    }

    /// How long the bar stays disabled after a hand-down. Covers a row's
    /// bounded focus claim (8 retries, 80 ms apart) with some margin.
    private static let contentHandoffLockNanoseconds: UInt64 = 800_000_000

    private func lockBarForContentHandoff() {
        barLockGeneration += 1
        let generation = barLockGeneration
        isBarLockedForContentHandoff = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.contentHandoffLockNanoseconds)
            guard generation == barLockGeneration else { return }
            isBarLockedForContentHandoff = false
        }
    }

    private func unlockBar() {
        barLockGeneration += 1
        isBarLockedForContentHandoff = false
    }

    /// Push a route on behalf of a bar element (search button, profile /
    /// For You panel rows). Marks the stack so popping back to root hands
    /// focus to the bar instead of letting the engine free-resolve into
    /// the row band.
    private func navigateFromBar(_ route: Route) {
        switch route {
        case .watchlist:
            showPersonalRoot(.watchlist)
            return
        case .favorites:
            showPersonalRoot(.favorites)
            return
        case .requestsHub:
            showPersonalRoot(.requests)
            return
        default:
            break
        }

        barOwnsFocusOnPopToRoot = true
        router.navigate(to: route)
    }

    /// Opens Search for a Siri request as if the bar's Search button had been
    /// picked: Search replaces the stack (including a Search already open)
    /// and Back returns focus to the bar.
    ///
    /// Video playback closes the way Menu closes it. A player started from a
    /// detail page is a route and leaves with the pop; one started from a
    /// card is a cover and is dismissed here. An audiobook stops, as Back
    /// stops it. An open sign-out confirmation or Add Profile form is
    /// cancelled; Search takes focus instead of the profile button.
    ///
    /// A Siri press on this TV's remote means someone here is taking over, so
    /// an idle phone remote-control session ends the way the standby screen's
    /// Disconnect Remote button ends it. Standby would otherwise cover Search.
    private func openRequestedSearch() {
        guard let request = router.requestedSearch else { return }
        router.requestedSearch = nil
        siriSearchRequest = request
        // Global search replaces Live TV. Stop the stream so audio cannot
        // continue behind Search and dismiss either Live TV cover.
        LiveTVStore.shared.tvPanel = nil
        LiveTVStore.shared.stream.stop()
        if controlReceiver.standbyState != nil {
            controlReceiver.disconnectRemoteControl()
        }
        router.presentedPlayer = nil
        if audioStore.isShowingFullPlayer {
            Task { await audioStore.close() }
        }
        router.pendingRemoval = nil
        router.cancelAddProfile()
        closePanelForContentHandoff()
        if !router.path.isEmpty {
            router.popToRoot()
        }
        navigateFromBar(.search)
    }

    #if DEBUG
    /// Opens a page for `AgentAutomation` the way the bar and its menus do, so
    /// focus ends up where a person's press would leave it.
    private func openForAgent(_ request: AgentAutomation.ShellRequest) {
        switch request {
        case .library(let library):
            guard let type = TVLibraryTabType.allCases.first(where: { $0.matches(library) }) else { return }
            commitScope(type: type, library: library, pill: nil)
        case .tab(.recommendations): selectRoot(.recommendations)
        case .tab(.calendar): selectRoot(.calendar)
        case .tab: selectRoot(.home)
        case .route(let route):
            closePanelForContentHandoff()
            navigateFromBar(route)
        }
    }
    #endif

    private func showPersonalRoot(_ destination: TVPersonalRootDestination) {
        router.popToRoot()
        barOwnsFocusOnPopToRoot = false
        suppressTopMenuFocusForContentHandoff()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: SiloTheme.normalDuration)) {
            personalRoot = destination
            openPanel = nil
        }
        panelEntersFocus = false
        panelHasFocus = false
        DispatchQueue.main.async {
            contentFocusRequest += 1
        }
    }

    /// Change Account from the profile menu, pushed like the menu's other
    /// destinations so Back returns focus to the bar.
    private func showChangeAccount() {
        barOwnsFocusOnPopToRoot = true
        router.showChangeAccount()
    }

    private func loadCurrentProfile() async {
        let authority = currentLibraryAuthority
        if avatarAuthority != authority {
            loadedProfile = nil
            avatarAuthority = authority
        }
        guard let profileId = authority?.profileId, profileId == AuthService.shared.profileId else {
            loadedProfile = nil
            return
        }

        // Paint the avatar from the startup prefetch immediately; the fetch
        // below reconciles (and joins the prefetch's request when it is
        // still in flight rather than issuing a second one).
        if currentProfile == nil,
           let cached: [UserProfile] = ResponseCache.shared.get(CacheKey.profiles) {
            loadedProfile = cached.first(where: { $0.id == profileId })
        }

        do {
            let profiles = try await StartupContentPrefetcher.fetchProfiles()
            guard !Task.isCancelled, currentLibraryAuthority == authority else { return }
            loadedProfile = profiles.first(where: { $0.id == profileId })
        } catch {
            // Keep the cached avatar on a transient failure; it already
            // matches the active profile id.
        }
    }

    @ViewBuilder
    private func routeContent(for route: Route) -> some View {
        RouteDestinationView(route) {
            hostRouteContent(for: route)
        }
    }

    /// Routes whose Apple TV page differs from the other shells.
    @ViewBuilder
    private func hostRouteContent(for route: Route) -> some View {
        switch route {
        case .tvDetailPlayer(let play):
            PlayerView(detailPlayback: play)
        case .player(let contentId, let startFromBeginning, let resumePosition, let prefersLastUsedVersion, let libraryId):
            PlayerView(
                contentId: contentId,
                libraryId: libraryId,
                startFromBeginning: startFromBeginning,
                resumePositionOverride: resumePosition,
                prefersLastUsedVersion: prefersLastUsedVersion
            )
        case .liveTV, .liveChannel:
            // The guide is a root page and shows the player as its own cover.
            EmptyView()
        case .search:
            SearchView(usesTVTopMenuInset: false, seededQuery: $siriSearchRequest)
        case .serverSetup:
            // Pushed from the server list's "Add Server" button and
            // Settings › Accounts' "Add a server" — staying on the nav stack
            // means the tvOS back button returns to the previous active
            // server instead of dropping the authenticated tree entirely.
            // Successful `connect()` flips authState to
            // `.needsLogin` and replaces this view tree.
            TVServerSetupView(router: router)
        default:
            UnknownRouteView()
        }
    }
}

#endif
