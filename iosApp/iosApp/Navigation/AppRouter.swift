import SwiftUI

extension EnvironmentValues {
    /// Set only by library browse surfaces; detail destinations carry a copy in their route.
    @Entry var browseLibraryId: Int? = nil
    /// The Movies or Shows filter of the library page around a row, set
    /// with `browseLibraryId`. A collection the row opens keeps it.
    @Entry var browseMediaScope: LibraryVideoScope? = nil
    /// False where picking a title must not start solo playback (the Watch
    /// Party picker). Cards keep Select but drop their Play/Pause action.
    @Entry var allowsDirectPlayback = true
    /// Shared by the cards and the detail they open, so the detail can
    /// grow out of the tapped card. Set on iPhone and iPad only.
    @Entry var detailZoomNamespace: Namespace.ID? = nil
}

extension Notification.Name {
    /// Posted by `HTTPClient` when a token refresh fails against the
    /// active server. `ContentView` observes it and drops to the login
    /// screen — the registry entry is preserved so the user only has to
    /// re-enter credentials.
    static let siloSessionExpired = Notification.Name("siloSessionExpired")
    /// Posted when a playback-only remote handoff session expires. The TV
    /// restores its persistent identity instead of routing the app to login.
    static let temporaryRemoteAuthExpired = Notification.Name("temporaryRemoteAuthExpired")
    /// Posted when the account remains valid but the selected profile was
    /// removed or its saved PIN proof is no longer accepted.
    static let siloProfileSelectionRequired = Notification.Name(
        "siloProfileSelectionRequired"
    )
    /// Posted by `HTTPClient` when the server answers 403
    /// `profile_verification_required` to a request that carried the active
    /// profile's current proof. The object is a
    /// ``ProfileVerificationRequiredEvent``. `ContentView` hands it to
    /// `AuthService`, which runs the invalid-profile recovery and then posts
    /// ``siloProfileSelectionRequired``.
    static let siloProfileVerificationRequired = Notification.Name(
        "siloProfileVerificationRequired"
    )
}

/// Auth state machine and navigation state for every Apple platform.
/// Main-actor isolated because SwiftUI observes all of its state.
@MainActor
@Observable
final class AppRouter {

    // MARK: - Auth State Machine

    /// Every auth-state transition funnels through this one property, whether
    /// it originates here or in a screen that assigns it directly (cold-launch
    /// resolution in `ContentView`, the server list, the tvOS tab bar). The
    /// observer is therefore the complete session timeline — the single most
    /// useful artifact for "I got logged out" and "it won't let me in", which
    /// are otherwise unreproducible. Transitions that leave the state
    /// unchanged are dropped so a re-entrant reset can't pad the timeline.
    var authState: AuthState = .loading {
        didSet {
            // Consume the cause unconditionally: a no-op assignment must not
            // leave a stale reason to be misattributed to the next transition.
            let reason = pendingAuthStateReason ?? "external"
            pendingAuthStateReason = nil
            // Re-read even when the state is unchanged: a server switch can
            // commit `.authenticated` over `.authenticated` under a new owner.
            authenticatedOwner = authState == .authenticated ? sessionOwner() : nil
            if authState != .needsPasswordChange { passwordChangeAccount = nil }
            // Add Profile's PIN prompt and form belong to the profile that
            // was open when the menu row was chosen. Any route change, even
            // to Home again under another account or profile, closes them.
            if addProfileRequest != nil { addProfileRequest = nil }
            if isProfileSwitcherPresented { isProfileSwitcherPresented = false }
            justOpenedAccount = nil
            #if os(tvOS)
            // Back reopens the closed profile only from the picker Switch
            // Profile opened. Any later route, including another account's
            // picker, belongs to someone else.
            profileSwitchReturn = nil
            #endif
            if authState == .needsProfile {
                // With no account open, or while the person has yet to
                // choose one, the profile flow starts at Change Account
                // (spec §4.1, §4.2); otherwise a fresh picker for the open
                // account, which may have just changed.
                showsChangeAccountRoot = accountStores.auth.openAccount == nil || choosesAccountFirst
                profileFlowRevision &+= 1
            } else if authState == .authenticated {
                choosesAccountFirst = false
            }
            if authState != .needsProfile || showsChangeAccountRoot { pickerStart = nil }
            // The cover belongs to one profile opening. Any other route, such
            // as a picker that asks again, has something to show.
            if authState != .authenticated, !opensProfileFromPicker { profileCover = nil }
            guard oldValue != authState else { return }
            recordAuthStateBreadcrumb(from: oldValue, to: authState, reason: reason)
            // Leaving the authenticated state is an identity boundary: a video
            // still playing in PiP belongs to the old identity and must not
            // survive into the next one, so its engagement (engine + server
            // session) is ended here rather than waiting on a view callback
            // that treats engaged PiP as a presentation handoff.
            if authState != .authenticated {
                pendingSoloPlayback = nil
                watchPartySheetPresented = false
                pendingWatchPartyPresentation = nil
                PlayerIdentityBoundary.endVideo()
                dismissItemDetail()
            }
        }
    }

    /// Why the next `authState` assignment is happening, staged by the router
    /// action about to perform it and consumed by the observer above. Assigns
    /// made from outside this type leave it nil and are recorded as
    /// `external`; the destination state still tells the story.
    @ObservationIgnored private var pendingAuthStateReason: String?

    // MARK: - Return After Re-Authentication

    /// Who the app is signed in as while it shows the main screens. Read once
    /// on entering `.authenticated`, because by the time a session expires
    /// its account and profile have already been cleared.
    @ObservationIgnored private var authenticatedOwner: SessionOwner?
    /// Where the person was when their session expired. Consumed by the next
    /// `resetToHome()`.
    @ObservationIgnored private var sessionReturnPoint: SessionReturnPoint?
    /// The signed-in server, account and profile. Tests replace it.
    @ObservationIgnored var sessionOwner: () -> SessionOwner? = { SessionOwner.current() }

    #if os(tvOS)
    // MARK: - Leaving Switch Profile

    /// The profile Switch Profile closed and where the person was, while the
    /// picker it opened is up. Back on that picker reopens both.
    private(set) var profileSwitchReturn: ProfileSwitchReturn?
    /// A Back on the picker is reopening the closed profile.
    private(set) var isCancellingProfileSwitch = false
    /// One Switch Profile at a time, so a second press can't close the
    /// picker's return.
    @ObservationIgnored private var isSwitchingProfile = false
    /// Advances each time the app leaves the foreground, so a switch or a
    /// Back still in flight then gives up its way back.
    @ObservationIgnored private var foregroundSession = 0
    /// The shell's current page, kept up to date by `TVMainTabView`, so a
    /// switch started anywhere (Settings too) knows the page under it.
    @ObservationIgnored var tvShellPlace: TVShellPlace?
    /// The page a cancelled switch returns to, read by the next shell.
    @ObservationIgnored private(set) var restoredShellPlace: TVShellPlace?
    #endif

    // MARK: - Temporary Password

    /// The account the password change is for, while it shows. The server
    /// refuses that account's profiles until the change finishes, so asking
    /// for them again (a server connect that completes after the hand-off)
    /// stays on the password change instead of a picker that can't load.
    @ObservationIgnored private var passwordChangeAccount: SignedInAccount?
    /// The active server and its signed-in account. Tests replace it.
    @ObservationIgnored var signedInAccount: () -> SignedInAccount = { SignedInAccount.current() }

    // MARK: - Navigation Stack

    /// One sign-out, removal, or switch runs at a time; repeated taps
    /// can't queue another behind it.
    @ObservationIgnored var isSigningOut = false
    /// An account switch is running and routes when it ends (`openAccount`).
    @ObservationIgnored var isOpeningAccount = false
    /// The account `openAccount` just opened, until its picker is left.
    @ObservationIgnored var justOpenedAccount: AccountSelection?
    /// The stores an account switch works on. Tests replace them.
    @ObservationIgnored var accountStores = AccountSessions.Stores.live
    private var accountError: (message: String, origin: AccountAlertScene)?
    var accountActionError: String? {
        get { accountError?.message }
        set {
            accountError = newValue.map { ($0, .main) }
            closeSwitcherForAccountError()
        }
    }

    func setAccountActionError(_ message: String, originScene: AccountAlertScene) {
        accountError = (message, originScene)
        closeSwitcherForAccountError()
    }

    /// The main window's alert can't present over the switcher.
    private func closeSwitcherForAccountError() {
        guard isProfileSwitcherPresented, accountError != nil, accountActionErrorScene == .main else { return }
        isProfileSwitcherPresented = false
    }

    // MARK: - Accounts

    /// What the sign-in screen is for when it isn't a first sign-in: adding
    /// an account on a saved server, or an account signing in again.
    var accountSignIn: AccountSignInRequest?
    /// A sign-out, server removal, or replacement waiting for the person to
    /// confirm it (`AccountRemovalConfirmationModifier`).
    var pendingRemoval: AccountRemovalRequest?

    // Resolve the destination at presentation time. Settings can close or
    // reopen in another window while we wait for download totals or sign-out.
    var settingsScene: AccountAlertScene?
    var pendingRemovalScene: AccountAlertScene {
        destination(for: pendingRemoval?.originScene)
    }
    var accountActionErrorScene: AccountAlertScene {
        destination(for: accountError?.origin)
    }

    private func destination(for origin: AccountAlertScene?) -> AccountAlertScene {
        guard let origin, origin == settingsScene else { return .main }
        return origin
    }

    /// Add Profile was chosen in the profile menu and its new-profile form
    /// is up (`AddProfileFromMenuModifier`).
    var addProfileRequest: AddProfileRequest?
    /// Reads the profile list before Add Profile shows, or after it closes.
    @ObservationIgnored var addProfileLookup: Task<Void, Never>?
    /// The profile menu's profile and account switcher is up
    /// (`ProfileSwitcherModifier`; not on Apple TV).
    var isProfileSwitcherPresented = false
    /// What the picker does as soon as it opens, chosen in the switcher.
    @ObservationIgnored private(set) var pickerStart: PickerStart?

    func takePickerStart() -> PickerStart? {
        defer { pickerStart = nil }
        return pickerStart
    }

    private var opensProfileFromPicker: Bool {
        if case .open = pickerStart { return true }
        return false
    }

    /// The profile being opened, drawn over the app until its Home is ready
    /// (`ProfileOpeningCoverModifier`; not on Apple TV).
    struct ProfileCover: Identifiable {
        let id = UUID()
        let profile: UserProfile
    }

    static let profileCoverFade = 0.2
    private(set) var profileCover: ProfileCover?

    /// Keeps a cover already up for the same profile, so it doesn't redraw.
    func coverApp(opening profile: UserProfile) {
        guard profileCover?.profile.id != profile.id else { return }
        profileCover = ProfileCover(profile: profile)
    }

    func uncoverApp() {
        profileCover = nil
    }

    /// Uncovers Home once `content` has loaded. A slow server can't hold it
    /// back past `limit`: Home then shows what it has and fills in.
    func uncoverApp(after content: Task<Void, Never>, limit: Duration = .seconds(5)) {
        guard let id = profileCover?.id else { return }
        func uncover() {
            if profileCover?.id == id { profileCover = nil }
        }
        Task {
            await content.value
            uncover()
        }
        Task {
            try? await Task.sleep(for: limit)
            uncover()
        }
    }

    /// The person asked for the picker (Switch Profile), so it shows even
    /// when there is only one profile to choose.
    var pickerRequestedByPerson = false
    /// Profile Selection asked for a choice while several accounts are saved
    /// (spec §4.2): the person chooses the account before a profile. Stays
    /// set through a sign-in or server setup started from Change Account, so
    /// backing out returns to it as the root, until an account is chosen or
    /// signs in.
    @ObservationIgnored var choosesAccountFirst = false
    /// The profile flow's root is Change Account, not the picker: no account
    /// is open (after a sign-out or an expiry) while another can be chosen,
    /// or the person chooses the account first. Set with each `.needsProfile`.
    private(set) var showsChangeAccountRoot = false
    /// Changes with each `.needsProfile`, so the picker is rebuilt for the
    /// account that is open now.
    private(set) var profileFlowRevision = 0

    /// Navigation path for pre-authentication flows, and the single stack on
    /// macOS and tvOS.
    private var rootPath = NavigationPath()

    #if os(iOS)
    /// The top-level destination currently selected in `MainTabView`. Kept in
    /// sync with `TabView(selection:)` so `path` and `navigate(to:)` target the
    /// active tab's `NavigationStack`.
    var activeDestinationID: MainTabDestinationID = .app(.home)
    /// Per-destination navigation stacks owned by each tab's `NavigationStack`.
    private var tabPaths: [MainTabDestinationID: NavigationPath] = [:]
    /// Per-destination route mirrors corresponding to `tabPaths`.
    @ObservationIgnored private var tabPushedRoutes: [MainTabDestinationID: [PushedRoute]] = [:]
    #endif

    /// Navigation path for push/pop within the active flow (the selected tab's
    /// stack while authenticated on iOS, or `rootPath` during sign-in and on
    /// macOS/tvOS).
    var path: NavigationPath {
        get {
            #if os(iOS)
            if authState == .authenticated {
                return tabPaths[activeDestinationID, default: NavigationPath()]
            }
            #endif
            return rootPath
        }
        set {
            #if os(iOS)
            if authState == .authenticated {
                tabPaths[activeDestinationID] = newValue
                return
            }
            #endif
            rootPath = newValue
        }
    }

    /// A route pushed through the router. `fromRelatedRail` marks a title
    /// opened from another title's "More like this" rail (see
    /// `openRelatedTitle`).
    struct PushedRoute {
        let route: Route
        let fromRelatedRail: Bool
    }

    /// Routes pushed through the router on `rootPath`, mirrored because
    /// `NavigationPath` is opaque. Entries past `path.count` are stale (the
    /// system Back button pops the path directly), so read `visiblePushedRoutes`
    /// instead.
    @ObservationIgnored private var pushedRoutes: [PushedRoute] = []

    private var activePushedRoutes: [PushedRoute] {
        get {
            #if os(iOS)
            if authState == .authenticated {
                return tabPushedRoutes[activeDestinationID] ?? []
            }
            #endif
            return pushedRoutes
        }
        set {
            #if os(iOS)
            if authState == .authenticated {
                tabPushedRoutes[activeDestinationID] = newValue
                return
            }
            #endif
            pushedRoutes = newValue
        }
    }

    /// The routes currently on the active stack, oldest first. The Mac sidebar
    /// reads this to highlight the row that matches the page in view, and
    /// closing the Requests screens reads it to find them.
    var visiblePushedRoutes: [Route] {
        activePushedRoutes.prefix(path.count).map(\.route)
    }

    #if os(iOS)
    /// Binding to a specific tab destination's `NavigationStack` path.
    func pathBinding(for destinationID: MainTabDestinationID) -> Binding<NavigationPath> {
        Binding(
            get: { self.tabPaths[destinationID, default: NavigationPath()] },
            set: { self.tabPaths[destinationID] = $0 }
        )
    }

    /// The visible pushed routes for a specific tab destination, oldest first.
    func visiblePushedRoutes(for destinationID: MainTabDestinationID) -> [Route] {
        let currentPath = tabPaths[destinationID] ?? NavigationPath()
        let routes = tabPushedRoutes[destinationID] ?? []
        return routes.prefix(currentPath.count).map(\.route)
    }

    /// Pops a specific tab's navigation stack back to its root.
    func popToRoot(for destinationID: MainTabDestinationID) {
        tabPaths[destinationID] = NavigationPath()
        tabPushedRoutes[destinationID] = []
    }

    /// With the sidebar hidden, the shortcut hosts the selected library's
    /// stack. Return the old stack before borrowing the next one.
    func changeFoldedLibrary(from previous: Int?, to next: Int?) {
        guard previous != next else { return }
        let shortcut = MainTabDestinationID.app(.libraries)
        for id in [previous, next].compactMap({ $0 }) {
            let direct = MainTabDestinationID.library(id)
            (tabPaths[shortcut], tabPaths[direct]) = (tabPaths[direct], tabPaths[shortcut])
            (tabPushedRoutes[shortcut], tabPushedRoutes[direct]) = (tabPushedRoutes[direct], tabPushedRoutes[shortcut])
        }
    }

    /// Moves all visible routes from `source`'s stack onto `destination`'s
    /// stack, optionally inserting `bottomRoute` underneath them. When
    /// `preservingDestination` is true, keeps `destination`'s existing visible
    /// stack underneath the transferred chain so Back returns through the
    /// user's prior screen on that tab. Used when an iPad sidebar-only
    /// destination (Search, Requests, or a direct library) adapts into compact
    /// tabs so pushed sub-screens stay intact with working Back navigation.
    func transferStack(
        from source: MainTabDestinationID,
        to destination: MainTabDestinationID,
        prepending bottomRoute: Route? = nil,
        preservingDestination: Bool = false
    ) {
        guard source != destination else { return }
        let sourcePath = tabPaths[source] ?? NavigationPath()
        let sourceRoutes = Array((tabPushedRoutes[source] ?? []).prefix(sourcePath.count))
        tabPaths[source] = NavigationPath()
        tabPushedRoutes[source] = []

        var combined: [PushedRoute]
        if preservingDestination {
            let destinationPath = tabPaths[destination] ?? NavigationPath()
            combined = Array((tabPushedRoutes[destination] ?? []).prefix(destinationPath.count))
        } else {
            combined = []
        }
        if let bottomRoute, combined.last?.route != bottomRoute {
            combined.append(PushedRoute(route: bottomRoute, fromRelatedRail: false))
        }
        combined.append(contentsOf: sourceRoutes)
        tabPushedRoutes[destination] = combined
        tabPaths[destination] = NavigationPath(combined.map(\.route))
    }

    /// Reverses a compact-mode `transferStack(..., prepending: separatorRoute,
    /// preservingDestination: true)` when an iPad window widens back to regular
    /// width. If `separatorRoute` is still sitting at `prefixCount` on `source`
    /// (typically `.app(.home)`), restores `source`'s original prefix and moves
    /// any routes pushed above `separatorRoute` back onto `destination`.
    /// Returns `true` when the stack was restored.
    @discardableResult
    func restoreTransferredStack(
        from source: MainTabDestinationID,
        to destination: MainTabDestinationID,
        separatorRoute: Route,
        prefixCount: Int,
        keepSeparator: Bool = false
    ) -> Bool {
        // A toolbar push must not erase a sidebar destination's own history.
        // Leave the push on its original tab if both stacks are in use.
        guard source != destination, prefixCount >= 0,
              tabPaths[destination]?.isEmpty != false else { return false }
        let sourcePath = tabPaths[source] ?? NavigationPath()
        let visible = Array((tabPushedRoutes[source] ?? []).prefix(sourcePath.count))
        guard visible.indices.contains(prefixCount),
              visible[prefixCount].route == separatorRoute else {
            return false
        }

        let restoredPrefix = Array(visible.prefix(keepSeparator ? prefixCount + 1 : prefixCount))
        let restoredTail = Array(visible.dropFirst(prefixCount + 1))

        tabPushedRoutes[source] = restoredPrefix
        tabPaths[source] = NavigationPath(restoredPrefix.map(\.route))
        tabPushedRoutes[destination] = restoredTail
        tabPaths[destination] = NavigationPath(restoredTail.map(\.route))
        return true
    }
    #endif

    private func recordPush(_ route: Route, replacingTop: Bool = false, fromRelatedRail: Bool = false) {
        let kept = max(0, path.count - (replacingTop ? 1 : 0))
        activePushedRoutes = Array(activePushedRoutes.prefix(kept)) + [PushedRoute(route: route, fromRelatedRail: fromRelatedRail)]
    }

    // MARK: - Item Detail Presentation

    #if os(iOS)
    var presentedItemDetail: ItemDetailPresentation?
    var itemDetailPath = NavigationPath()

    /// Mirror of `itemDetailPath`, kept like `pushedRoutes`: entries past
    /// `itemDetailPath.count` are stale.
    @ObservationIgnored private var itemDetailPushedRoutes: [PushedRoute] = []

    private func appendToItemDetail(_ route: Route, fromRelatedRail: Bool = false) {
        itemDetailPushedRoutes = Array(itemDetailPushedRoutes.prefix(itemDetailPath.count))
            + [PushedRoute(route: route, fromRelatedRail: fromRelatedRail)]
        itemDetailPath.append(route)
    }

    /// The open detail card's pages, oldest first: its root, then the pages
    /// pushed inside it. Empty when no card is open.
    var visibleItemDetailRoutes: [Route] {
        guard let presentedItemDetail else { return [] }
        let root: Route = if let request = presentedItemDetail.request {
            .requestDetail(mediaType: request.mediaType, tmdbId: request.tmdbId)
        } else if let section = presentedItemDetail.section {
            .sectionCatalog(section)
        } else if let boxSet = presentedItemDetail.boxSet {
            .boxSet(id: boxSet.id, libraryId: boxSet.libraryId)
        } else {
            .itemDetail(contentId: presentedItemDetail.contentId, libraryId: presentedItemDetail.libraryId)
        }
        return [root] + itemDetailPushedRoutes.prefix(itemDetailPath.count).map(\.route)
    }

    /// A match can split just one library from a shared title. Keep the path
    /// and its mirror in step so Back and More Like This use the new identity.
    func applyMetadataChange(_ event: MetadataItemChangeEvent) {
        guard var root = presentedItemDetail else { return }
        if root.request == nil, root.section == nil, root.boxSet == nil,
           let id = event.replacement(for: root.contentId, library: root.libraryId) {
            root.contentId = id
            root.resumeContext = nil
            itemDetailSeriesSelection = nil
            presentedItemDetail = root
        }
        var routes = Array(itemDetailPushedRoutes.prefix(itemDetailPath.count))
        var changed = false
        for index in routes.indices {
            let entry = routes[index]
            guard case let .itemDetail(id, _, library, _) = entry.route,
                  let newID = event.replacement(for: id, library: library) else { continue }
            routes[index] = PushedRoute(route: .itemDetail(contentId: newID, libraryId: library),
                                        fromRelatedRail: entry.fromRelatedRail)
            changed = true
        }
        if changed {
            itemDetailPushedRoutes = routes
            itemDetailPath = NavigationPath(routes.map(\.route))
        }
    }

    /// Kept current by the tab view: true while its window would split a
    /// detail page (see `PhoneDetailHeroLayout.usesSplitLayout`), as on an
    /// iPad or the iPhone Duo's open display held in landscape. A page sheet
    /// there is a centered card (about 930 x 710 on an 11-inch iPad) over a
    /// near-black dimmed page, so details opened then fill the window.
    var presentsItemDetailFullWindow = false
    /// Set by the open detail while its TV remote or a TV picker is up.
    /// They live in the detail's own state, which a refit would discard.
    var itemDetailShowsControl = false
    /// Active detail-owned sheets (such as Add to Collection) that must finish
    /// dismissing before `refitItemDetail()` reconstructs the presentation.
    var itemDetailDeferredRefitCount = 0
    /// The season and episode chosen on the open detail's series page, so a
    /// refit reopens it there rather than where it first opened.
    @ObservationIgnored private var itemDetailSeriesSelection: SeriesDetailContext?

    /// Opens or restores the detail card in the presentation the window calls
    /// for now. Request details stay sheets: their page has no split layout
    /// and would stretch one column across the window. Row pages fill it, as
    /// their grids widen to fit.
    private func openItemDetail(_ presentation: ItemDetailPresentation?) {
        if presentation?.id != presentedItemDetail?.id {
            itemDetailSeriesSelection = nil
        }
        presentedItemDetail = presentation.map { presentation in
            var presentation = presentation
            presentation.fillsWindow = fillsWindow(presentation)
            return presentation
        }
    }

    private func fillsWindow(_ presentation: ItemDetailPresentation) -> Bool {
        presentsItemDetailFullWindow && presentation.request == nil
    }

    /// Moves an open detail to the presentation the window now calls for,
    /// as when the iPhone Duo unfolds. Skipped while a player, the TV
    /// remote, or a TV picker is up over the detail, since the move would
    /// close it; each calls this again once it has dismissed.
    func refitItemDetail() {
        guard presentedPlayer == nil,
              !itemDetailShowsControl,
              itemDetailDeferredRefitCount == 0,
              var presentation = presentedItemDetail,
              presentation.fillsWindow != fillsWindow(presentation)
        else { return }
        if let selection = itemDetailSeriesSelection {
            presentation.contentId = selection.seriesContentId
            presentation.resumeContext = selection
        }
        openItemDetail(presentation)
    }

    func itemDetailSeriesSelectionDidChange(_ selection: SeriesDetailContext) {
        itemDetailSeriesSelection = selection
    }
    #endif

    // MARK: - Player Presentation

    var presentedPlayer: PlayerPresentation?

    /// The iOS detail sheet that owns a newly presented player; nil elsewhere.
    private var currentDetailPresentationID: UUID? {
        #if os(iOS)
        presentedItemDetail?.id
        #else
        nil
        #endif
    }

    /// A transfer is already addressed to this device. Keep the visible
    /// detail sheet as its owner and bypass the outgoing LAN interceptor.
    func presentRemoteStart(_ command: SiloRemoteCommand, start: SiloRemoteStart, position: Double?) -> UUID? {
        guard presentedPlayer == nil, let content = command.contentId,
              let fileId = command.fileId.flatMap(Int.init) else { return nil }
        let presentation = PlayerPresentation(
            contentId: content, fileId: fileId, pinsVersion: true,
            audioTrackIndex: command.track(command.audioTrackId, kind: "audio"),
            subtitleTrackIndex: nil, startFromBeginning: false, resumePosition: position,
            prefersLastUsedVersion: false, returnToContentId: nil, detailPresentationID: currentDetailPresentationID,
            remoteStart: start, posterURL: nil, backdropURL: nil
        )
        presentedPlayer = presentation
        return presentation.id
    }

    struct SoloPlaybackChoice {
        let roomId: String
        let selectionRevision: Int64
        let play: @MainActor (AppRouter) -> Void
    }
    var pendingSoloPlayback: SoloPlaybackChoice?

    // The party picker never calls a solo presentation. A title page can,
    // and the owner must decide before a local player replaces the room.
    private func needsPartyDeparture(_ play: @escaping @MainActor (AppRouter) -> Void) -> Bool {
        let party = WatchPartySession.shared
        guard party.isEngaged, let room = party.room else { return false }
        pendingSoloPlayback = SoloPlaybackChoice(roomId: room.roomId, selectionRevision: room.selectionRevision, play: play)
        return true
    }

    func leavePartyAndPlay(_ choice: SoloPlaybackChoice) {
        pendingSoloPlayback = nil
        let party = WatchPartySession.shared
        guard party.isEngaged, let room = party.room, room.roomId == choice.roomId,
              room.selectionRevision == choice.selectionRevision else { return }
        party.leaveRoom()
        choice.play(self)
    }

    // The sheet binding clears before the full-screen dismissal finishes.
    // The lobby restores focus after the native presenter hands it back.
    private(set) var watchPartySheetPresented = false
    @ObservationIgnored private var pendingWatchPartyPresentation: WatchPartyPlaybackContext?

    func watchPartySheetWillPresent() { watchPartySheetPresented = true }

    func watchPartySheetDidDismiss() {
        watchPartySheetPresented = false
        if let context = pendingWatchPartyPresentation { presentWatchParty(context) }
    }

    func presentWatchParty(_ context: WatchPartyPlaybackContext?) {
        pendingWatchPartyPresentation = context
        guard let context else {
            if presentedPlayer?.watchPartyContext != nil {
                // A party sheet open over the player goes with it, and its
                // dismissal is not reliably reported.
                watchPartySheetPresented = false
                presentedPlayer = nil
            }
            return
        }
        if watchPartySheetPresented, presentedPlayer?.watchPartyContext == nil { return }
        pendingWatchPartyPresentation = nil
        guard presentedPlayer?.watchPartyContext != context else { return }
        #if os(iOS) || os(tvOS)
        LiveTVStore.shared.stream.stop()
        #endif
        // Reuse the active presenter's cover, including a detail-owned player,
        // and replace only the player inside it. Presenting a new cover would
        // race its dismissal, and SwiftUI briefly mounts the next player in
        // the outgoing cover: that player binds the room, then leaves it.
        var presentation = PlayerPresentation(libraryId: context.libraryId,
            contentId: context.contentId, fileId: context.fileId,
            audioTrackIndex: nil, subtitleTrackIndex: nil,
            startFromBeginning: false, resumePosition: context.startPosition,
            prefersLastUsedVersion: false, returnToContentId: nil,
            detailPresentationID: presentedPlayer?.detailPresentationID ?? currentDetailPresentationID,
            watchPartyContext: context, posterURL: nil, backdropURL: nil)
        if let presentedPlayer { presentation.coverID = presentedPlayer.coverID }
        presentedPlayer = presentation
    }

    #if os(iOS)
    /// Where a streaming play request should go. Installed by the root view
    /// with the SiloControl client so every local-play entry point (detail
    /// page, home rail badge, deep links, restored alerts) routes through one
    /// decision instead of each call site re-checking the remote session.
    /// Returns true when the request was taken by an engaged TV.
    /// `replaceConsent` is set once the user agreed to replace what the TV
    /// is playing, so the TV doesn't ask them a second time.
    var remotePlaybackInterceptor: ((_ request: SiloControlPlaybackRequest, _ replaceConsent: SiloControlReplaceConsent?) async -> Bool)?
    /// Tells the user that the TV they just chose for a play is gone.
    var reportEngagedTVLeft: (() -> Void)?
    /// Whether a TV is engaged right now, for sites that must not open the
    /// local player at all (a PiP restore) rather than route a request.
    var isRemotePlaybackEngaged: (() -> Bool)?

    /// True while the interceptor is deciding; a second Play in that window
    /// must not slip past it and open the local player.
    private(set) var isRoutingRemotePlayback = false

    /// An offline play requested while a TV is engaged. A download can only
    /// play on the phone, so instead of silently starting a second player the
    /// root view asks: play here, or send the streamed version to the TV.
    struct OfflinePlayChoice: Identifiable, Equatable {
        let id = UUID()
        let presentation: PlayerPresentation
        let request: SiloControlPlaybackRequest
    }
    var pendingOfflinePlayChoice: OfflinePlayChoice?

    /// A play requested while the engaged TV is already playing a different
    /// title. Replacing what someone may be watching deserves a confirmation,
    /// so the root view asks before the request goes to the TV.
    struct ReplaceRemotePlaybackChoice: Identifiable, Equatable {
        let id = UUID()
        let play: SiloControlPlay
        let currentTitle: String
        let currentContentId: String?
        let targetName: String
        /// Who was asked.
        let scope = AccountScope.current
    }
    var pendingReplaceRemotePlayback: ReplaceRemotePlaybackChoice?

    /// Installed by the root view: the title the engaged TV is playing right
    /// now, or nil when it is idle, so the router knows whether a play
    /// would replace something.
    var remotePlaybackCurrentTitle: (() -> (title: String, contentId: String?, targetName: String)?)?

    func confirmReplaceRemotePlayback() {
        guard let choice = pendingReplaceRemotePlayback else { return }
        pendingReplaceRemotePlayback = nil
        guard choice.scope == .current else { return }
        let consent = SiloControlReplaceConsent(contentId: choice.currentContentId)
        switch choice.play {
        case .title(let request): sendToChosenTV(request, consent)
        case .channel(let channel): sendToChosenTV(channel, consent)
        }
    }

    /// Live TV on the engaged TV. Installed by the root view with the interceptor.
    struct RemoteChannels {
        /// A TV is engaged. An older one that is known to play no channels is not.
        let isEngaged: () -> Bool
        /// What the viewer asks for now. It holds for them and for this TV.
        let pick: () -> SiloControlPick
        /// Whether that TV plays channels, once its connection is up and it has
        /// said so. Nil when it did not answer, or nobody wants the pick now.
        let isSupported: (SiloControlPick) async -> Bool?
        /// It is on one. A change of channel replaces nothing that asks.
        let isOnChannel: () -> Bool
        /// As `remotePlaybackInterceptor`.
        let play: (_ channel: LiveTVChannel, _ replaceConsent: SiloControlReplaceConsent?, _ pick: SiloControlPick) async -> Bool
    }
    var remoteChannels: RemoteChannels?

    /// True when the engaged TV takes `channel`, or the user is asked first.
    private func sendsToTV(_ channel: LiveTVChannel, in store: LiveTVStore) -> Bool {
        guard let remoteChannels, remoteChannels.isEngaged() else { return false }
        guard !isRoutingRemotePlayback else { return true }
        isRoutingRemotePlayback = true
        let pick = remoteChannels.pick()
        Task {
            defer { isRoutingRemotePlayback = false }
            switch await remoteChannels.isSupported(pick) {
            case nil: return
            case false?: store.stream.tune(channel, store: store)
            case true?:
                if !remoteChannels.isOnChannel(), let now = remotePlaybackCurrentTitle?() {
                    pendingReplaceRemotePlayback = ReplaceRemotePlaybackChoice(
                        play: .channel(channel), currentTitle: now.title, currentContentId: now.contentId, targetName: now.targetName
                    )
                } else if await !remoteChannels.play(channel, nil, pick) {
                    reportEngagedTVLeft?()
                }
            }
        }
        return true
    }

    private func sendToChosenTV(_ channel: LiveTVChannel, _ consent: SiloControlReplaceConsent?) {
        guard let remoteChannels else { return }
        let pick = remoteChannels.pick()
        Task { if await !remoteChannels.play(channel, consent, pick) { reportEngagedTVLeft?() } }
    }

    /// The TV can leave while the user is asked. They chose it, so the play
    /// does not go to this device instead.
    private func sendToChosenTV(_ request: SiloControlPlaybackRequest, _ consent: SiloControlReplaceConsent?) {
        guard let remotePlaybackInterceptor else { return }
        Task { if await !remotePlaybackInterceptor(request, consent) { reportEngagedTVLeft?() } }
    }

    /// User chose the phone for a pending offline play.
    func confirmOfflinePlayHere() {
        guard let choice = pendingOfflinePlayChoice else { return }
        pendingOfflinePlayChoice = nil
        presentedPlayer = choice.presentation
    }

    /// User chose the TV for a pending offline play: the streamed version
    /// goes through the same interceptor as any other play.
    func sendPendingOfflinePlayToTV() {
        guard let choice = pendingOfflinePlayChoice else { return }
        pendingOfflinePlayChoice = nil
        sendToChosenTV(choice.request, nil)
    }
    #endif

    // MARK: - Tab Selection

    /// One-shot tab-switch request, consumed (and cleared) by `MainTabView`,
    /// which owns the actual selection state. Routed here so leaf screens —
    /// e.g. the Downloads empty state's "Browse Libraries" — can jump tabs
    /// without threading a selection binding through the tree.
    var requestedTab: AppTab?

    /// Set by a completed sign-in, including setup from a nearby phone: a
    /// household with exactly one profile and no PIN goes straight to Home
    /// instead of a one-person picker.
    var skipsSingleProfilePicker = false

    /// A nearby phone is in a session with the TV's first-run setup screen.
    /// Each sign-in it pushes makes its server active, and the setup screen
    /// routes on itself once the session ends, so nothing may navigate away
    /// from it before then.
    private(set) var companionRoot: String?
    var isReceivingCompanionSetup = false {
        didSet {
            guard isReceivingCompanionSetup != oldValue else { return }
            companionRoot = isReceivingCompanionSetup ? ServerRegistry.shared.activeServerId : nil
        }
    }

    func switchTab(to tab: AppTab) {
        requestedTab = tab
    }

    // MARK: - Search Requests

    /// Search opened with `query` filled in. A fresh `id` makes a repeated
    /// query a new request.
    struct SearchRequest: Equatable {
        let id = UUID()
        let query: String
    }

    #if os(iOS) || os(tvOS)
    /// One-shot Search request from Siri, consumed (and cleared) by the main
    /// tab view (`TVMainTabView` on tvOS), which owns tab selection and the
    /// navigation stack.
    var requestedSearch: SearchRequest?

    func requestSearch(query: String) {
        requestedSearch = SearchRequest(query: query)
    }
    #endif

    /// Present the player using the platform-appropriate path. iOS/iPadOS use
    /// a full-window cover; macOS pushes into the main navigation content so
    /// playback replaces the detail pane instead of opening in a sheet.
    func presentPlayer(
        contentId: String,
        libraryId: Int? = nil,
        fileId: Int? = nil,
        pinsVersion: Bool = false,
        audioTrackIndex: Int? = nil,
        subtitleTrackIndex: Int? = nil,
        startFromBeginning: Bool = false,
        resumePosition: Double? = nil,
        prefersLastUsedVersion: Bool = false,
        returnToContentId: String? = nil,
        posterURL: String? = nil,
        backdropURL: String? = nil,
        isPhoneLaunch: Bool = false
    ) {
        if needsPartyDeparture({ router in
            router.presentPlayer(contentId: contentId, libraryId: libraryId, fileId: fileId, pinsVersion: pinsVersion,
                                 audioTrackIndex: audioTrackIndex, subtitleTrackIndex: subtitleTrackIndex,
                                 startFromBeginning: startFromBeginning, resumePosition: resumePosition,
                                 prefersLastUsedVersion: prefersLastUsedVersion, returnToContentId: returnToContentId,
                                 posterURL: posterURL, backdropURL: backdropURL, isPhoneLaunch: isPhoneLaunch)
        }) { return }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .focus,
            tag: "Navigation",
            message: "player presented",
            attrs: ["target": .string("player"), "action": .string("present")]
        )
        #endif
        #if os(macOS)
        if let fileId {
            navigate(to: .playerWithFile(
                contentId: contentId,
                fileId: fileId,
                pinsVersion: pinsVersion,
                audioTrackIndex: audioTrackIndex,
                subtitleTrackIndex: subtitleTrackIndex,
                startFromBeginning: startFromBeginning,
                resumePosition: resumePosition,
                libraryId: libraryId
            ))
        } else {
            navigate(to: .player(
                contentId: contentId,
                startFromBeginning: startFromBeginning,
                resumePosition: resumePosition,
                prefersLastUsedVersion: prefersLastUsedVersion,
                libraryId: libraryId
            ))
        }
        #else
        let presentation = PlayerPresentation(
            libraryId: libraryId,
            contentId: contentId,
            fileId: fileId,
            pinsVersion: pinsVersion,
            audioTrackIndex: audioTrackIndex,
            subtitleTrackIndex: subtitleTrackIndex,
            startFromBeginning: startFromBeginning,
            resumePosition: resumePosition,
            prefersLastUsedVersion: prefersLastUsedVersion,
            returnToContentId: returnToContentId,
            detailPresentationID: currentDetailPresentationID,
            isPhoneLaunch: isPhoneLaunch,
            posterURL: posterURL,
            backdropURL: backdropURL
        )
        #if os(iOS)
        if let remotePlaybackInterceptor {
            // Decide the destination before touching `presentedPlayer`, so
            // an engaged TV never sees the local cover flash. The request
            // mirrors the values the local player would have used.
            let request = SiloControlPlaybackRequest(
                contentId: contentId,
                fileId: fileId,
                audioTrackIndex: audioTrackIndex,
                subtitleTrackIndex: subtitleTrackIndex,
                startFromBeginning: startFromBeginning,
                resumePosition: resumePosition,
                pinsVersion: pinsVersion
            )
            guard !isRoutingRemotePlayback else { return }
            // The TV is mid-title and this is a different one: ask first.
            // Same title (a Resume of what is already on) goes straight through.
            if let now = remotePlaybackCurrentTitle?(),
               now.contentId != contentId {
                pendingReplaceRemotePlayback = ReplaceRemotePlaybackChoice(
                    play: .title(request),
                    currentTitle: now.title,
                    currentContentId: now.contentId,
                    targetName: now.targetName
                )
                return
            }
            isRoutingRemotePlayback = true
            Task {
                defer { isRoutingRemotePlayback = false }
                if await remotePlaybackInterceptor(request, nil) { return }
                presentedPlayer = presentation
            }
            return
        }
        #endif
        presentedPlayer = presentation
        #endif
    }

    /// Confirm departure before a channel can replace the room, including
    /// streams that play inside the guide without opening a player cover.
    func watchChannel(_ channel: LiveTVChannel, in store: LiveTVStore) {
        guard channel.supportsPlayback, !channel.isLive || store.usesLiveGuide else { return }
        if needsPartyDeparture({ router in
            router.watchChannel(channel, in: store)
        }) { return }
        #if os(iOS)
        if sendsToTV(channel, in: store) { return }
        #endif
        #if os(iOS) || os(tvOS)
        // Keep a single player when the viewer switches between
        // a scheduled library channel and a live stream.
        store.stream.tune(channel, store: store)
        #else
        navigate(to: .liveChannel(channelId: channel.id))
        #endif
    }

    /// Play a new shuffle's first pick from its beginning. The up-next screen
    /// then offers the shuffle's picks until the viewer stops. A shuffle
    /// always plays here: an engaged TV would play the first pick alone.
    func presentShuffle(_ shuffle: APIv2Shuffle) {
        if needsPartyDeparture({ router in
            router.presentShuffle(shuffle)
        }) { return }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .focus,
            tag: "Navigation",
            message: "player presented",
            attrs: ["target": .string("player"), "action": .string("shuffle")]
        )
        var presentation = PlayerPresentation(
            contentId: shuffle.current.contentId,
            fileId: nil,
            audioTrackIndex: nil,
            subtitleTrackIndex: nil,
            startFromBeginning: true,
            resumePosition: nil,
            prefersLastUsedVersion: false,
            returnToContentId: nil,
            detailPresentationID: currentDetailPresentationID,
            posterURL: shuffle.current.posterUrl,
            backdropURL: shuffle.current.backdropUrl
        )
        presentation.shuffle = shuffle
        presentedPlayer = presentation
        #endif
    }

    /// Present offline playback of a completed download. iOS/iPadOS use a
    /// full-window cover; macOS pushes the offline player route.
    func presentOfflinePlayer(
        downloadId: String,
        contentId: String,
        startFromBeginning: Bool = false,
        resumePosition: Double? = nil
    ) {
        if needsPartyDeparture({ router in
            router.presentOfflinePlayer(downloadId: downloadId, contentId: contentId,
                                        startFromBeginning: startFromBeginning, resumePosition: resumePosition)
        }) { return }
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .focus,
            tag: "Navigation",
            message: "offline player presented",
            attrs: ["target": .string("offlinePlayer"), "action": .string("present")]
        )
        #endif
        #if os(macOS)
        navigate(to: .offlinePlayer(
            downloadId: downloadId,
            contentId: contentId,
            startFromBeginning: startFromBeginning,
            resumePosition: resumePosition
        ))
        #else
        let presentation = PlayerPresentation(
            contentId: contentId,
            fileId: nil,
            audioTrackIndex: nil,
            subtitleTrackIndex: nil,
            startFromBeginning: startFromBeginning,
            resumePosition: resumePosition,
            prefersLastUsedVersion: false,
            returnToContentId: nil,
            offlineDownloadId: downloadId,
            detailPresentationID: currentDetailPresentationID,
            posterURL: nil,
            backdropURL: nil
        )
        #if os(iOS)
        if isRemotePlaybackEngaged?() == true {
            pendingOfflinePlayChoice = OfflinePlayChoice(
                presentation: presentation,
                request: SiloControlPlaybackRequest(
                    contentId: contentId,
                    fileId: nil,
                    audioTrackIndex: nil,
                    subtitleTrackIndex: nil,
                    startFromBeginning: startFromBeginning,
                    resumePosition: resumePosition
                )
            )
            return
        }
        #endif
        presentedPlayer = presentation
        #endif
    }

    // MARK: - Actions

    #if os(iOS)
    /// Each presentation site sees only the player it owns.
    func playerPresentation(forDetailID detailID: UUID?) -> PlayerPresentation? {
        guard let presentedPlayer, presentedPlayer.detailPresentationID == detailID else { return nil }
        return presentedPlayer
    }

    /// An outgoing cover must not close a newer player or the detail below it.
    func dismissPlayerPresentation(id: UUID) {
        guard presentedPlayer?.id == id else { return }
        presentedPlayer = nil
    }

    /// A pull-down on a pushed actor/episode page means Back, not close sheet.
    func goBackInItemDetail() {
        guard presentedItemDetail != nil, !itemDetailPath.isEmpty else { return }
        itemDetailPath.removeLast()
    }

    func itemDetailPresentationDidDismiss() {
        // The sheet binding clears its item before this callback. A delayed
        // callback from an old sheet must not erase a newly opened detail.
        guard presentedItemDetail == nil else { return }
        itemDetailPath = NavigationPath()
        itemDetailShowsControl = false
        #if DEBUG
        DetailLoadTrace.detailDismissed()
        #endif
        // Cards offered while the page was up were held back; the screen
        // under it is the one the next tap comes from.
        DetailPrewarmer.shared.reofferVisible()
    }
    #endif

    #if os(macOS)
    /// The Mac pushes its player as a route, so opening another page from the
    /// sidebar, the menu bar or Settings would end playback.
    var isPlayerOnScreen: Bool {
        switch visiblePushedRoutes.last {
        case .player, .playerWithFile, .offlinePlayer, .liveChannel: return true
        default: return false
        }
    }
    #endif

    #if !os(tvOS)
    /// A detail page or the player is in front of the screen that offered
    /// cards to `DetailPrewarmer`, whose requests would compete with it.
    var isShowingDetailOrPlayer: Bool {
        if presentedPlayer != nil { return true }
        #if os(iOS)
        return presentedItemDetail != nil
        #else
        if case .itemDetail = visiblePushedRoutes.last { return true }
        return isPlayerOnScreen
        #endif
    }
    #endif

    /// Push a route onto the navigation stack.
    func navigate(to route: Route) {
        #if os(iOS)
        if case .itemDetail(let contentId, _, let libraryId, let context) = route {
            presentItemDetail(contentId: contentId, libraryId: libraryId, resumeContext: context)
            return
        }
        // Request detail opens in the same bottom card as a library title,
        // with its pull-down dismissal and nested navigation.
        if case .requestDetail(let mediaType, let tmdbId) = route {
            recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "present")
            if presentedItemDetail == nil {
                itemDetailPath = NavigationPath()
                openItemDetail(ItemDetailPresentation(
                    request: .init(mediaType: mediaType, tmdbId: tmdbId)
                ))
            } else {
                appendToItemDetail(route)
            }
            return
        }
        // A row's full page opens in the same card, so titles opened from it
        // push inside the card and pull-down returns to the row.
        if case .sectionCatalog(let target) = route {
            recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "present")
            if presentedItemDetail == nil {
                itemDetailPath = NavigationPath()
                openItemDetail(ItemDetailPresentation(section: target))
            } else {
                appendToItemDetail(route)
            }
            return
        }
        // A box set opens in the title card too; its movies then push inside
        // the card, so Back returns to the box set.
        if case .boxSet(let id, let libraryId) = route {
            recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "present")
            if presentedItemDetail == nil {
                itemDetailPath = NavigationPath()
                openItemDetail(ItemDetailPresentation(boxSet: .init(id: id, libraryId: libraryId)))
            } else {
                appendToItemDetail(route)
            }
            return
        }
        #endif

        recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "navigate")

        #if os(iOS)
        // Person pages reached from Cast & Crew belong to the detail card's
        // navigation stack. Keeping them inside the sheet means Back returns to
        // the title the user opened instead of revealing an unrelated route that
        // was pushed behind the still-presented card. A collection opened
        // from a title's collections row stays in the card the same way.
        if presentedItemDetail != nil, route.opensInsideItemDetail {
            appendToItemDetail(route)
            return
        }
        #endif

        recordPush(route)
        #if os(tvOS)
        // On the HD, the player can already be loading while the detail
        // transition still blocks Play/Pause. Hand it focus immediately.
        if case .tvDetailPlayer = route, AppleDecodeCapabilities.isAppleTVHD {
            withoutStackCrossfade { path.append(route) }
            return
        }
        #endif
        path.append(route)
    }

    /// Opens item detail. `zoomSourceID` names the card artwork that was
    /// tapped, so the detail grows out of it; it applies only when this
    /// opens the card, not to pages pushed inside one.
    func presentItemDetail(
        contentId: String,
        libraryId: Int? = nil,
        resumeContext: SeriesDetailContext? = nil,
        zoomSourceID: UUID? = nil
    ) {
        #if DEBUG
        DetailLoadTrace.begin(contentId: contentId, libraryId: libraryId)
        #endif
        #if os(iOS)
        recordScreenBreadcrumbInBackground(target: "itemDetail", action: "present")
        if presentedItemDetail == nil {
            itemDetailPath = NavigationPath()
            openItemDetail(ItemDetailPresentation(
                contentId: contentId,
                libraryId: libraryId,
                resumeContext: resumeContext,
                zoomSourceID: zoomSourceID
            ))
        } else {
            appendToItemDetail(Route.itemDetail(contentId: contentId, libraryId: libraryId, seriesContext: resumeContext))
        }
        #else
        navigate(to: .itemDetail(contentId: contentId, libraryId: libraryId, seriesContext: resumeContext))
        #endif
    }

    func presentContinueWatchingDetail(for item: SectionItem, libraryId: Int? = nil, zoomSourceID: UUID? = nil) {
        if let context = SeriesDetailContext(item: item) {
            DetailSeedStore.offer(.section(item), opening: context.seriesContentId)
            presentItemDetail(
                contentId: context.seriesContentId,
                libraryId: libraryId,
                resumeContext: context,
                zoomSourceID: zoomSourceID
            )
            return
        }
        // Movies, audio and incomplete legacy episode payloads retain their
        // existing destination; a missing parent must not make a card inert.
        DetailSeedStore.offer(.section(item), opening: item.contentId)
        presentItemDetail(contentId: item.contentId, libraryId: libraryId, zoomSourceID: zoomSourceID)
    }

    /// Opens a title picked from another title's "More like this" rail.
    /// The first hop from a title pushes, so Back returns to that title. A
    /// hop from a page such a rail opened replaces that page, so however
    /// many recommendations someone follows, two Backs leave the chain: one
    /// to the title it started from, one to wherever that title was opened.
    /// Picking the starting title again goes back to it instead of opening
    /// a second copy.
    func openRelatedTitle(contentId: String) {
        let route = Route.itemDetail(contentId: contentId)
        #if os(iOS)
        guard presentedItemDetail != nil else {
            presentItemDetail(contentId: contentId)
            return
        }
        let visible = visibleItemDetailRoutes
        let inViewFromRail = itemDetailPushedRoutes.prefix(itemDetailPath.count).last?.fromRelatedRail ?? false
        switch Self.relatedTitleStep(
            to: contentId, inView: visible.last, inViewFromRail: inViewFromRail, start: visible.dropLast().last
        ) {
        case .alreadyShowing:
            break
        case .push:
            recordScreenBreadcrumb(target: "itemDetail", action: "present")
            appendToItemDetail(route, fromRelatedRail: true)
        case .replaceTop:
            recordScreenBreadcrumb(target: "itemDetail", action: "replace")
            itemDetailPath.removeLast()
            appendToItemDetail(route, fromRelatedRail: true)
        case .returnToStart:
            recordScreenBreadcrumb(target: "previous", action: "back")
            itemDetailPath.removeLast()
        }
        #else
        let visible = pushedRoutes.prefix(path.count)
        switch Self.relatedTitleStep(
            to: contentId, inView: visible.last?.route,
            inViewFromRail: visible.last?.fromRelatedRail ?? false, start: visible.dropLast().last?.route
        ) {
        case .alreadyShowing:
            break
        case .push:
            recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "navigate")
            recordPush(route, fromRelatedRail: true)
            path.append(route)
        case .replaceTop:
            replaceCurrent(with: route, fromRelatedRail: true)
        case .returnToStart:
            goBack()
        }
        #endif
    }

    private enum RelatedTitleStep {
        case alreadyShowing, push, replaceTop, returnToStart
    }

    /// `inView` is the page on screen and `start` the page under it. A
    /// second tap on the same card, or on the title just returned to, can
    /// arrive while the page is still changing; it opens nothing.
    private static func relatedTitleStep(
        to contentId: String, inView: Route?, inViewFromRail: Bool, start: Route?
    ) -> RelatedTitleStep {
        if inView?.itemDetailContentId == contentId { return .alreadyShowing }
        guard inViewFromRail else { return .push }
        return start?.itemDetailContentId == contentId ? .returnToStart : .replaceTop
    }

    /// Close the complete bottom-presented detail flow and discard any nested
    /// episode/person navigation so the next title always opens at its root.
    func dismissItemDetail() {
        #if os(iOS)
        presentedItemDetail = nil
        itemDetailPath = NavigationPath()
        #endif
    }

    /// Swap the top route instead of pushing, so sideways hops between
    /// sibling pages (e.g. one recommendation to the next, see
    /// `openRelatedTitle`) don't stack up — Back exits the chain in one step.
    func replaceCurrent(with route: Route, fromRelatedRail: Bool = false) {
        recordScreenBreadcrumb(target: route.diagnosticsTarget, action: "replace")
        recordPush(route, replacingTop: true, fromRelatedRail: fromRelatedRail)
        if !path.isEmpty {
            path.removeLast()
        }
        path.append(route)
    }

    /// Pop the top route from the stack.
    func goBack() {
        guard !path.isEmpty else { return }
        recordScreenBreadcrumb(target: "previous", action: "back")
        path.removeLast()
    }

    /// Pop to root of the current navigation stack.
    func popToRoot() {
        recordScreenBreadcrumb(target: "root", action: "popToRoot")
        path = NavigationPath()
        activePushedRoutes = []
    }

    /// The server answered that requests are unavailable: close the Requests
    /// screens in view (hub, My Requests, request detail) back to whatever
    /// opened them. Only the run of Requests pages on top closes; a title
    /// opened from Requests stays, and Requests pages under it close once
    /// they are back in view. Callers decide when requests are unavailable
    /// (`RequestsFeatureStore.isKnownUnavailable`).
    func closeRequestsScreens() {
        #if os(iOS)
        // The detail card covers the main stack, which waits until it closes.
        let cardRoutes = visibleItemDetailRoutes
        if !cardRoutes.isEmpty {
            let count = RequestsRouteVisibility.requestsRoutesOnTop(cardRoutes)
            guard count > 0 else { return }
            recordScreenBreadcrumb(target: "requestsUnavailable", action: "close")
            if count == cardRoutes.count {
                dismissItemDetail()
            } else {
                itemDetailPath.removeLast(count)
            }
            return
        }
        var closedAny = false
        for destinationID in Array(tabPaths.keys) {
            let routes = visiblePushedRoutes(for: destinationID)
            let count = RequestsRouteVisibility.requestsRoutesOnTop(routes)
            guard count > 0 else { continue }
            closedAny = true
            var updated = tabPaths[destinationID] ?? NavigationPath()
            updated.removeLast(count)
            tabPaths[destinationID] = updated
        }
        if closedAny {
            recordScreenBreadcrumb(target: "requestsUnavailable", action: "close")
        }
        #else
        let count = RequestsRouteVisibility.requestsRoutesOnTop(visiblePushedRoutes)
        guard count > 0 else { return }
        recordScreenBreadcrumb(target: "requestsUnavailable", action: "close")
        path.removeLast(count)
        #endif
    }

    /// The sign-in screen is showing because the session expired. It says so
    /// instead of just appearing. Cleared once the user signs in or leaves
    /// sign-in.
    var showsSessionExpired = false

    /// An address to fill in on the next server-setup screen (adding the
    /// server a TV sign-in link names). Read once.
    private var serverSetupPrefill: String?

    func prefillServerSetup(with url: String) { serverSetupPrefill = url }

    func consumeServerSetupPrefill() -> String? {
        defer { serverSetupPrefill = nil }
        return serverSetupPrefill
    }

    /// Transition to profile selection after successful login.
    /// `choosingAccountFirst` starts it at Change Account instead of the
    /// open account's picker.
    func showProfileSelection(choosingAccountFirst: Bool = false) {
        if let request = accountSignIn {
            accountSignIn = nil
            finishAccountSignIn(request)
        }
        if let account = passwordChangeAccount {
            guard account != signedInAccount() else {
                showPasswordChange()
                return
            }
            passwordChangeAccount = nil
        }
        showsSessionExpired = false
        recordScreenBreadcrumb(target: "profileSelection", action: "reset")
        clearStack(before: .needsProfile)
        choosesAccountFirst = choosingAccountFirst
        setAuthState(.needsProfile, reason: "showProfileSelection")
    }

    /// The account must replace a temporary password before it can pick a
    /// profile. Leaving it chooses a profile, or signs out.
    func showPasswordChange() {
        showsSessionExpired = false
        recordScreenBreadcrumb(target: "passwordChange", action: "reset")
        clearStack(before: .needsPasswordChange)
        setAuthState(.needsPasswordChange, reason: "showPasswordChange")
        passwordChangeAccount = signedInAccount()
    }

    /// The temporary password was replaced and the session no longer carries
    /// its restriction: continue to profile selection, unless the app left
    /// the password change meanwhile.
    func finishPasswordChange() {
        passwordChangeAccount = nil
        guard authState == .needsPasswordChange else { return }
        showProfileSelection()
    }

    /// User-initiated profile switching has one persistence and cache
    /// boundary regardless of which menu or settings surface initiated it.
    func switchProfile() { showPicker(starting: nil) }

    /// Closes the open profile and shows its account's picker, which goes on
    /// with `start` when there is one. `start` belongs to the profile and
    /// account it was chosen under. Closing the profile can wait on the
    /// server, and if either changes meanwhile, as when Profile Selection
    /// asks again on a return from the background, that route stands.
    func showPicker(starting start: PickerStart?) {
        #if os(tvOS)
        guard !isSwitchingProfile else { return }
        isSwitchingProfile = true
        #endif
        Task { @MainActor in
            #if os(tvOS)
            defer { isSwitchingProfile = false }
            let session = foregroundSession
            let returnPoint = currentReturnPoint()
            let place = tvShellPlace
            #endif
            let scope = start == nil ? nil : AccountScope.current
            // Closing the profile resets its cards, so the cover goes first.
            if profileCover != nil { try? await Task.sleep(for: .seconds(Self.profileCoverFade)) }
            let result = await completeRequestedProfileSwitch(from: scope)
            if let scope {
                let now = AccountScope.current
                guard authState == .authenticated, now?.serverId == scope.serverId,
                      now?.localAccountId == scope.localAccountId else {
                    uncoverApp()
                    return
                }
            }
            guard result.switched else {
                uncoverApp()
                // A refusal here leaves the user on the current screen with no
                // visible change, which reads as "the app ignored me".
                Self.recordAuthActionBreadcrumb(reason: "switchProfile", outcome: "refused")
                if start != nil { accountActionError = AppLanguage.string(.shellErrorIdentityChanged) }
                return
            }
            pickerRequestedByPerson = true
            pickerStart = start
            #if os(tvOS)
            // From a pushed screen (Settings) the shell's stack would pop
            // while fading out and leave the picker with nothing focused, so
            // Back would reach the system instead of the picker.
            withoutStackCrossfade { showProfileSelection() }
            if let closed = result.closed, authState == .needsProfile, foregroundSession == session {
                profileSwitchReturn = ProfileSwitchReturn(closed: closed, returnPoint: returnPoint, place: place)
            }
            #else
            showProfileSelection()
            #endif
        }
    }

    #if os(tvOS)
    /// Back on the picker Switch Profile opened: the closed profile opens
    /// again, with the proof it had, on the page it was on. If it can't, the
    /// picker stays.
    func cancelProfileSwitch() {
        guard let saved = profileSwitchReturn, !isCancellingProfileSwitch else { return }
        isCancellingProfileSwitch = true
        let picker = profileFlowRevision
        let session = foregroundSession
        Task { @MainActor in
            defer { isCancellingProfileSwitch = false }
            do {
                try await AuthService.shared.reopenProfile(saved.closed)
            } catch {
                // The picker stays, and Back on it now does what it does on
                // any other picker.
                Self.recordAuthActionBreadcrumb(reason: "cancelProfileSwitch", outcome: "refused")
                profileSwitchReturn = nil
                return
            }
            guard await keepReopenedProfile(saved.closed, startedIn: session, onPicker: picker) else { return }
            StartupContentPrefetcher.prefetchAuthenticatedContent()
            sessionReturnPoint = saved.returnPoint
            restoredShellPlace = saved.place
            resetToHome()
            // Behind the page, so a slow server never holds the picker.
            Task { await PlayerSettings.shared.refreshFromServer() }
        }
    }

    /// The restored page has been shown.
    func didRestoreShellPlace() {
        restoredShellPlace = nil
    }

    /// The app left the foreground: a picker it comes back to is a fresh
    /// choice, not one to back out of.
    func forgetProfileSwitchReturn() {
        foregroundSession &+= 1
        profileSwitchReturn = nil
    }

    /// Whether the reopened profile stays: only while the app never left the
    /// foreground and the picker Back was pressed on is still the one up.
    /// Otherwise that screen keeps its route, and the profile closes again
    /// unless something else already opened Home.
    private func keepReopenedProfile(_ closed: ClosedProfile, startedIn session: Int, onPicker picker: Int) async -> Bool {
        if foregroundSession == session, authState == .needsProfile, profileFlowRevision == picker {
            return true
        }
        if authState != .authenticated {
            _ = await AuthService.shared.beginExplicitProfileSelection(expectedProfileID: closed.profileID)
        }
        return false
    }
    #endif

    /// Transition to the authenticated home screen. After a session expiry,
    /// the same profile of the same account returns to the screens it was on.
    func resetToHome() {
        SessionConfiguration.shared.seed()
        recordScreenBreadcrumb(target: "home", action: "reset")
        accountSignIn = nil
        AccountDirectory.shared.reload()
        let returnPoint = sessionReturnPoint
        sessionReturnPoint = nil
        clearStack(before: .authenticated)
        setAuthState(.authenticated, reason: "resetToHome")
        guard let returnPoint, returnPoint.restores(for: authenticatedOwner) else { return }
        recordScreenBreadcrumb(target: "previous", action: "restoreAfterSessionExpired")
        #if os(iOS)
        tabPaths = returnPoint.tabPaths
        tabPushedRoutes = returnPoint.tabPushedRoutes
        activeDestinationID = returnPoint.activeDestinationID
        itemDetailPath = returnPoint.itemDetailPath
        itemDetailPushedRoutes = returnPoint.itemDetailPushedRoutes
        openItemDetail(returnPoint.itemDetail)
        #else
        path = returnPoint.path
        activePushedRoutes = returnPoint.pushedRoutes
        #endif
    }

    /// Return to server setup (e.g., to change servers).
    func resetToServerSetup() {
        showsSessionExpired = false
        accountSignIn = nil
        sessionReturnPoint = nil
        recordScreenBreadcrumb(target: "serverSetup", action: "reset")
        clearStack(before: .needsServerSetup)
        skipsSingleProfilePicker = false
        setAuthState(.needsServerSetup, reason: "resetToServerSetup")
    }

    /// Commit an auth state produced after validating a server selection.
    /// Every previous screen belongs to the old server/session boundary.
    func resetAfterServerResolution(to state: AuthState) {
        showsSessionExpired = false
        sessionReturnPoint = nil
        recordScreenBreadcrumb(target: state.diagnosticsState, action: "reset")
        PlayerIdentityBoundary.endVideo()
        presentedPlayer = nil
        dismissItemDetail()
        clearStack(before: state)
        setAuthState(state, reason: "serverResolution")
    }

    /// "Sign In Again" after the session expired. Not an explicit sign-out:
    /// the next browser sign-in does not ask the provider for an account
    /// choice, so the same person is signed straight back in.
    func signOutAfterSessionExpired() {
        // Expired credentials are not a sign-out (spec §4.4): the account
        // and its downloads stay while it signs in again.
        Task {
            guard let serverId = ServerRegistry.shared.activeServerId,
                  let account = await TokenStore.shared.requestAccountId(onServer: serverId) else {
                // No saved account to sign in again: nothing to keep.
                routeWithoutSignedInAccount()
                return
            }
            beginSignIn(onServer: serverId, renewing: account)
        }
    }

    #if os(iOS)
    /// A TV approval to show again once the person has signed in after
    /// "Not you?" › another account. ContentView takes it (`takePendingDeviceApproval`).
    private(set) var pendingDeviceApproval: DeviceApprovalLink?

    func takePendingDeviceApproval() -> DeviceApprovalLink? {
        defer { pendingDeviceApproval = nil }
        return pendingDeviceApproval
    }

    /// A TV approval link named a saved server this device is signed out
    /// of: make it the active server and show its login screen. The TV's code
    /// returns to the approval card after that sign-in.
    func signIn(forTVApproval link: DeviceApprovalLink, on server: ServerEntry) {
        guard !isSigningOut else { return }
        pendingDeviceApproval = link
        Task { @MainActor in
            if ServerRegistry.shared.activeServerId != server.id {
                guard await ServerRegistry.shared.switchTo(serverId: server.id, resolveDestinationProfile: true) else {
                    pendingDeviceApproval = nil
                    accountActionError = AppLanguage.string(.accountErrorSwitchServerFailed)
                    return
                }
            }
            resetAfterServerResolution(to: await RestoredSessionAuthResolver.resolveValidated())
        }
    }

    /// "Not you?" › "Sign in with another account" on a TV approval for
    /// `server`: adds an account there, keeping every account already saved
    /// (spec §4.6). When the server advertises `select_account`
    /// (`choosingAccount`), the provider sign-in starts by itself with
    /// `prompt=select_account`, so the provider lets the person pick another
    /// account; otherwise the login screen waits. The TV's code returns to
    /// the approval card after that sign-in, which the new account approves.
    func addAccount(forTVApproval link: DeviceApprovalLink, on server: ServerEntry, choosingAccount: Bool) {
        guard !isSigningOut else { return }
        pendingDeviceApproval = link
        if choosingAccount {
            SelectAccountPrompt.shared.request(serverId: server.id, autoStart: true)
        }
        beginAddAccount(onServer: server.id)
    }
    #endif

    /// Whether the switch went ahead and, on Apple TV, the profile it closed.
    /// Off Apple TV, `scope` refuses to close any profile but its own.
    private func completeRequestedProfileSwitch(
        from scope: AccountScope? = nil
    ) async -> (switched: Bool, closed: ClosedProfile?) {
        #if os(tvOS)
        var closing = await AuthService.shared.openProfileForSwitch()
        if await AuthService.shared.beginExplicitProfileSelection(expectedProfileID: closing?.profileID) {
            return (true, closing)
        }
        guard await RemotePlaybackIdentityManager.shared.end() else {
            return (false, nil)
        }
        // The remote identity is gone; reopen the profile underneath it.
        closing = await AuthService.shared.openProfileForSwitch()
        let switched = await AuthService.shared.beginExplicitProfileSelection(expectedProfileID: closing?.profileID)
        return (switched, closing)
        #else
        return (await AuthService.shared.beginExplicitProfileSelection(expectedProfileID: scope?.profileId), nil)
        #endif
    }

    /// A refresh failed for the active server. Keep the registry entry,
    /// drop tokens (already done by the refresh path), and route to the
    /// login screen so the user can re-enter credentials. If no server
    /// is active at all (e.g. all removed), fall back to server setup.
    func expiredSession() {
        // The switch routes for this account itself, or already has.
        guard !isOpeningAccount, !isRenewingAccountOnActiveServer else { return }
        if let opened = justOpenedAccount,
           accountStores.needsSignIn(opened.localAccountId, onServer: opened.serverId) {
            showExpiredSignIn(account: opened.localAccountId, onServer: opened.serverId)
            return
        }
        sessionReturnPoint = currentReturnPoint()
        // The account stays saved with its downloads; it only has to sign
        // in again. Change Account offers it and the other saved accounts
        // (spec §4.4). The stacks swap in one update, as for a sign-out.
        withoutStackCrossfade {
            clearAllPaths()
            guard ServerRegistry.shared.hasActiveServer else {
                recordScreenBreadcrumb(target: "serverSetup", action: "sessionExpired")
                setAuthState(.needsServerSetup, reason: "sessionExpiredNoServer")
                return
            }
            let destination = signedOutDestination()
            accountSignIn = destination.renewalRequest
            switch destination {
            case .changeAccount:
                recordScreenBreadcrumb(target: "profileSelection", action: "sessionExpired")
                setAuthState(.needsProfile, reason: "sessionExpired")
            case .signIn:
                recordScreenBreadcrumb(target: "login", action: "sessionExpired")
                showsSessionExpired = true
                setAuthState(.needsLogin, reason: "sessionExpired")
            }
        }
    }

    /// Sign-in for a saved account on the active server is already showing.
    private var isRenewingAccountOnActiveServer: Bool {
        authState == .needsLogin && accountSignIn?.renewingAccountId != nil
            && accountSignIn?.serverId == accountStores.registry.activeServerId
    }

    /// The open screens, if there is anything beyond Home to return to.
    /// Captured before the auth-state change closes the detail card.
    private func currentReturnPoint() -> SessionReturnPoint? {
        guard authState == .authenticated, let authenticatedOwner else { return nil }
        #if os(iOS)
        let savedTabPaths = tabPaths.filter { !$0.value.isEmpty }
        guard !savedTabPaths.isEmpty || presentedItemDetail != nil || activeDestinationID != .app(.home) else {
            return nil
        }
        var savedTabPushedRoutes: [MainTabDestinationID: [PushedRoute]] = [:]
        for (destination, tabPath) in savedTabPaths {
            if let routes = tabPushedRoutes[destination] {
                savedTabPushedRoutes[destination] = Array(routes.prefix(tabPath.count))
            }
        }
        return SessionReturnPoint(
            owner: authenticatedOwner,
            path: path,
            pushedRoutes: Array(activePushedRoutes.prefix(path.count)),
            activeDestinationID: activeDestinationID,
            tabPaths: savedTabPaths,
            tabPushedRoutes: savedTabPushedRoutes,
            itemDetail: presentedItemDetail,
            itemDetailPath: itemDetailPath,
            itemDetailPushedRoutes: Array(itemDetailPushedRoutes.prefix(itemDetailPath.count))
        )
        #else
        guard !path.isEmpty else { return nil }
        return SessionReturnPoint(owner: authenticatedOwner, path: path, pushedRoutes: Array(activePushedRoutes.prefix(path.count)))
        #endif
    }

    func recordScreenBreadcrumb(target: String, action: String) {
        #if os(iOS) || os(tvOS)
        DiagnosticsCoordinator.recordBreadcrumb(
            category: .focus,
            tag: "Navigation",
            message: "screen changed",
            attrs: [
                "target": .string(target),
                "action": .string(action),
            ]
        )
        #endif
    }

    #if os(iOS)
    /// As `recordScreenBreadcrumb`, stamped now but written off the main
    /// thread: on a detail tap, the journal's file write held up the frame
    /// the detail opens in.
    private func recordScreenBreadcrumbInBackground(target: String, action: String) {
        let timestamp = Date()
        Self.breadcrumbQueue.async {
            DiagnosticsCoordinator.recordBreadcrumb(
                category: .focus,
                tag: "Navigation",
                message: "screen changed",
                attrs: [
                    "target": .string(target),
                    "action": .string(action),
                ],
                timestamp: timestamp
            )
        }
    }

    /// Serial, so these breadcrumbs keep their order.
    private static let breadcrumbQueue = DispatchQueue(label: "org.siloserver.silo.navigation-breadcrumbs", qos: .utility)
    #endif

    /// The auth-state timeline (essential tier): the new state and the router
    /// action that caused it, with no account, profile, or server identity.
    /// The previous state goes in the message: `phase` is registered for
    /// startup phases, and an unregistered key would reject the bundle.
    private func recordAuthStateBreadcrumb(from: AuthState, to: AuthState, reason: String) {
        #if os(iOS) || os(tvOS)
        DiagTrace.breadcrumb(
            .essential,
            category: .lifecycle,
            tag: "Auth",
            message: "auth state changed \(from.diagnosticsState) -> \(to.diagnosticsState)",
            attrs: [
                "state": .string(to.diagnosticsState),
                "reason": .string(reason),
            ]
        )
        #endif
    }

    /// Empties the navigation stack ahead of a move to `state`. When the
    /// state changes, the whole stack crossfades out, so popping it with
    /// animation shows nothing, and on Apple TV a pop still running in a stack
    /// that is being removed leaves the next screen refusing programmatic
    /// focus: Add server from Change Account opened server setup with nothing
    /// focused. Within the same state the pop animates as usual.
    private func clearAllPaths() {
        rootPath = NavigationPath()
        pushedRoutes = []
        #if os(iOS)
        tabPaths.removeAll()
        tabPushedRoutes.removeAll()
        activeDestinationID = .app(.home)
        #endif
    }

    private func clearStack(before state: AuthState) {
        #if os(iOS)
        let hasAnyStack = !rootPath.isEmpty || tabPaths.values.contains { !$0.isEmpty }
        guard hasAnyStack || activeDestinationID != .app(.home) else { return }
        #else
        guard !rootPath.isEmpty else { return }
        #endif
        if state == authState {
            clearAllPaths()
        } else {
            withoutStackCrossfade { clearAllPaths() }
        }
    }

    /// Records why the next `authState` assignment happens.
    func setAuthState(_ state: AuthState, reason: String) {
        pendingAuthStateReason = reason
        authState = state
    }

    /// Records an async router action that refused before reaching an
    /// `authState` change (a refused sign-out or profile switch).
    private static func recordAuthActionBreadcrumb(reason: String, outcome: String) {
        #if os(iOS) || os(tvOS)
        DiagTrace.breadcrumb(
            .essential,
            category: .lifecycle,
            tag: "Auth",
            message: "auth action completed",
            attrs: [
                "reason": .string(reason),
                "outcome": .string(outcome),
            ]
        )
        #endif
    }
}

extension LiveTVStore {
    @discardableResult
    func openHomeDestination(using router: AppRouter) -> Bool {
        guard let destination = takeHomeDestination() else { return false }
        if let channel = destination.channel, !LiveTVFeatureStore.shared.isKnownUnavailable {
            router.watchChannel(channel, in: self)
        }
        return true
    }
}
