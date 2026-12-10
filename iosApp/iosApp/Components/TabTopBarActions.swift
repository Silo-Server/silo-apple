import SwiftUI

#if os(iOS)
/// Pure adaptive toolbar decisions shared across root iOS tabs.
enum SiloRootToolbarLayout {
    /// Horizontal navigation bars (regular iPhone, Open Duo portrait, iPad)
    /// separate the Profile menu into its own trailing circle via a fixed
    /// spacer. Vertical edge bars (Closed Duo, Open Duo landscape) merge
    /// Profile into the primary glass pill so every icon stays equidistant and
    /// vertical space above the tab bar isn't lost to an uneven spacer gap.
    static func separatesProfileWithSpacer(verticalToolbarEdge: HorizontalEdge?) -> Bool {
        verticalToolbarEdge == nil
    }

    /// When a Live Activity constrains a vertical edge bar, an idle Remote
    /// button yields to native overflow first while an engaged TV session
    /// stays at standard priority alongside Search.
    static func remoteVisibilityPriority(isRemoteEngaged: Bool) -> SiloToolbarVisibilityPriority {
        isRemoteEngaged ? .standard : .low
    }

    /// Regular iPhones keep the bottom `PageDock` for switching Libraries and
    /// For You pages (leaving Search, Remote, and Profile in the top bar),
    /// while iPhone Duo places those section menus in the native dynamic
    /// toolbar across every pose (vertical edge rail when folded or open
    /// landscape, and top toolbar pill when open portrait).
    static func usesDuoToolbarMenus(
        isPhoneIdiom: Bool,
        verticalToolbarEdge: HorizontalEdge?,
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        guard isPhoneIdiom else { return false }
        return verticalToolbarEdge != nil
            || (horizontalSizeClass == .regular && verticalSizeClass == .regular)
    }
}

extension View {
    /// Attaches Silo's standard global toolbar actions (Search, Remote, and
    /// native Profile menu) to an iOS root navigation bar. Standard `Label`
    /// titles and SF Symbols allow iOS 27.1+ to group, compress, and overflow
    /// these items natively across horizontal and vertical edge bars.
    func siloRootToolbar(
        showsSearch: Bool = true,
        isEnabled: Bool = true,
        minimizesNavigationBar: Bool = true
    ) -> some View {
        modifier(SiloRootToolbarModifier(
            showsSearch: showsSearch,
            isEnabled: isEnabled,
            minimizesNavigationBar: minimizesNavigationBar,
            hasLeadingAction: false
        ) {
            EmptyView()
        })
    }

    /// Attaches Silo's global toolbar actions with an optional page-specific
    /// leading control grouped into the primary action pill (ahead of Search
    /// and Remote), keeping vertical edge bars compact and evenly spaced.
    func siloRootToolbar<LeadingAction: View>(
        showsSearch: Bool = true,
        isEnabled: Bool = true,
        minimizesNavigationBar: Bool = true,
        showsLeadingAction: Bool = true,
        @ViewBuilder leadingAction: () -> LeadingAction
    ) -> some View {
        modifier(SiloRootToolbarModifier(
            showsSearch: showsSearch,
            isEnabled: isEnabled,
            minimizesNavigationBar: minimizesNavigationBar,
            hasLeadingAction: showsLeadingAction,
            leadingAction: leadingAction
        ))
    }

    /// Places a single-row leading root page title (and optional compact
    /// subtitle) in `.topBarLeading` alongside the trailing toolbar actions,
    /// matching `HomeView`'s inline bar height so the first card row starts at
    /// the same vertical position across Home, Libraries, and For You in every
    /// horizontal and vertical bar pose.
    func siloRootLeadingTitle(
        _ title: String,
        subtitle: LocalizedStringResource? = nil
    ) -> some View {
        siloRootLeadingTitle(text: Text(title), subtitle: subtitle)
    }

    func siloRootLeadingTitle(
        _ title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil
    ) -> some View {
        siloRootLeadingTitle(text: Text(title), subtitle: subtitle)
    }

    private func siloRootLeadingTitle(
        text: Text,
        subtitle: LocalizedStringResource?
    ) -> some View {
        self
            .navigationTitle(text)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    SiloRootLeadingTitleLabel(
                        title: text,
                        subtitle: subtitle,
                        showsChevron: false
                    )
                }
                .siloHorizontalOnlyAxis()
                .siloHiddenToolbarBackground()
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
                .siloHorizontalOnlyAxis()
            }
    }

    /// Single-row leading root title wrapped in a native switcher `Menu` when
    /// `isMenuEnabled` is true (used on Libraries to switch libraries from the
    /// header without adding a second large-title navigation bar row).
    func siloRootLeadingTitleMenu<MenuContent: View>(
        _ title: String,
        subtitle: LocalizedStringResource? = nil,
        isMenuEnabled: Bool,
        @ViewBuilder menuContent: () -> MenuContent
    ) -> some View {
        self
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isMenuEnabled {
                        Menu {
                            menuContent()
                        } label: {
                            SiloRootLeadingTitleLabel(
                                title: Text(title),
                                subtitle: subtitle,
                                showsChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                        .menuOrder(.fixed)
                    } else {
                        SiloRootLeadingTitleLabel(
                            title: Text(title),
                            subtitle: subtitle,
                            showsChevron: false
                        )
                    }
                }
                .siloHorizontalOnlyAxis()
                .siloHiddenToolbarBackground()
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityHidden(true)
                }
                .siloHorizontalOnlyAxis()
            }
    }
}

private struct SiloRootLeadingTitleLabel: View {
    let title: Text
    let subtitle: LocalizedStringResource?
    let showsChevron: Bool

    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var maxTitleWidth: CGFloat {
        if verticalToolbarEdge != nil || horizontalSizeClass == .regular {
            return 320
        }
        return 184
    }

    var body: some View {
        CappedIdealWidthLayout(maxWidth: maxTitleWidth) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    title
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if showsChevron {
                        Image(systemName: "chevron.down")
                            .font(.caption)
                            .fontWeight(.bold)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.siloCaption)
                        .foregroundStyle(Color.siloSecondaryText)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Sizes a leading toolbar title to its natural width capped at `maxWidth`,
/// ignoring narrow `.zero` or default bar-button width probes from UIKit's
/// inline `UINavigationBar` so leading titles do not collapse to an ellipsis
/// while still truncating unusually long names before trailing toolbar items.
struct CappedIdealWidthLayout: Layout {
    let maxWidth: CGFloat

    static func resolvedWidth(
        naturalWidth: CGFloat,
        maxWidth: CGFloat
    ) -> CGFloat {
        min(max(0, naturalWidth), max(0, maxWidth))
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let natural = subview.sizeThatFits(.unspecified)
        let cappedWidth = Self.resolvedWidth(
            naturalWidth: natural.width,
            maxWidth: maxWidth
        )
        let fitted = subview.sizeThatFits(ProposedViewSize(width: cappedWidth, height: natural.height))
        return CGSize(width: cappedWidth, height: fitted.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}

private struct SiloRootToolbarModifier<LeadingAction: View>: ViewModifier {
    let showsSearch: Bool
    let isEnabled: Bool
    let minimizesNavigationBar: Bool
    let hasLeadingAction: Bool
    let leadingAction: LeadingAction

    @Environment(AppRouter.self) private var router
    @Environment(SiloControlClient.self) private var siloControl
    @Environment(PageDockHost.self) private var dockHost: PageDockHost?
    @Environment(\.mainTabDestinationID) private var tabDestinationID
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @State private var isShowingControlPicker = false
    private let profileStore = CurrentProfileStore.shared

    init(
        showsSearch: Bool,
        isEnabled: Bool,
        minimizesNavigationBar: Bool,
        hasLeadingAction: Bool,
        @ViewBuilder leadingAction: () -> LeadingAction
    ) {
        self.showsSearch = showsSearch
        self.isEnabled = isEnabled
        self.minimizesNavigationBar = minimizesNavigationBar
        self.hasLeadingAction = hasLeadingAction
        self.leadingAction = leadingAction()
    }

    func body(content: Content) -> some View {
        let separatesProfile = SiloRootToolbarLayout.separatesProfileWithSpacer(
            verticalToolbarEdge: verticalToolbarEdge
        )
        let remotePriority = SiloRootToolbarLayout.remoteVisibilityPriority(
            isRemoteEngaged: siloControl.remotePlaybackEngaged
        )
        content
            .toolbar {
                if isEnabled {
                    if hasLeadingAction {
                        ToolbarItem(placement: .topBarTrailing) {
                            leadingAction
                        }
                        .siloVisibilityPriority(.high)
                    }

                    if showsSearch {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                router.navigate(to: .search)
                            } label: {
                                Label(.topBarSearch, systemImage: "magnifyingglass")
                            }
                        }
                        .siloVisibilityPriority(.standard)
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        remoteToolbarControl
                    }
                    .siloVisibilityPriority(remotePriority)

                    if separatesProfile, #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        ProfileAvatarMenu(
                            profile: profileStore.profile,
                            usesToolbarLabel: true,
                            onOpenSettings: { router.navigate(to: .settings) },
                            onOpenRequests: { router.navigate(to: .requestsHub) },
                            onSwitchProfile: { router.switchProfile() },
                            onSignOut: { router.signOutAndReset() }
                        )
                    }
                    .siloVisibilityPriority(.high)
                }
            }
            .siloVerticalBarPrefersTabBar()
            .siloNavigationBarMinimizeOnScroll(
                isEnabled: isEnabled
                    && minimizesNavigationBar
                    && (dockHost?.tabBarMinimizesOnScroll(for: tabDestinationID) ?? true)
            )
            .sheet(isPresented: $isShowingControlPicker) {
                SiloControlTargetPickerView(request: nil, controller: siloControl)
            }
    }

    @ViewBuilder
    private var remoteToolbarControl: some View {
        if siloControl.remotePlaybackEngaged {
            Menu {
                SiloControlEngagedMenuItems(
                    controller: siloControl,
                    onShowRemote: { siloControl.showRemoteControl() },
                    onChooseTarget: { isShowingControlPicker = true }
                )
            } label: {
                Label(.castPickerRemoteControl, systemImage: "appletvremote.gen4.fill")
            }
            .siloControlEngagedAccessibility(siloControl)
        } else {
            Button {
                isShowingControlPicker = true
            } label: {
                Label(.castPickerRemoteControl, systemImage: "appletvremote.gen4")
            }
        }
    }
}
#endif

/// The shared right-hand action cluster used by non-iOS headers (macOS / tvOS
/// fallback). iOS root pages attach `siloRootToolbar()` to their native
/// `NavigationStack` toolbar instead.
struct TabTopBarActions: View {
    let onSearch: () -> Void
    let onOpenSettings: () -> Void
    /// Opens the media-requests hub. The menu row only renders when the
    /// server reports `requests_enabled`, so the closure is inert otherwise.
    let onOpenRequests: () -> Void
    let onSwitchProfile: () -> Void
    let onSignOut: () -> Void
    var axis: Axis = .horizontal
    var chromeScrollState: PageChromeScrollState? = nil

    private let profileStore = CurrentProfileStore.shared
    #if os(iOS)
    @Environment(SiloControlClient.self) private var siloControl
    @State private var isShowingControlPicker = false
    #endif

    var body: some View {
        #if os(macOS)
        // The Mac sidebar carries Search and the profile menu.
        EmptyView()
        #else
        actions
        #endif
    }

    #if !os(macOS)
    private var actions: some View {
        let layout = axis == .horizontal
            ? AnyLayout(HStackLayout(spacing: SiloTheme.topBarIconSpacing))
            : AnyLayout(VStackLayout(spacing: 6))
        return layout {
            TopBarIconButton(
                systemImage: "magnifyingglass",
                accessibilityLabel: .topBarSearch,
                action: onSearch
            )
            #if os(iOS)
            SiloControlModeButton(controller: siloControl) {
                isShowingControlPicker = true
            }
            #endif
            ProfileAvatarMenu(
                profile: profileStore.profile,
                onOpenSettings: onOpenSettings,
                onOpenRequests: onOpenRequests,
                onSwitchProfile: onSwitchProfile,
                onSignOut: onSignOut
            )
        }
        .pageChromePill(scrollState: axis == .horizontal ? chromeScrollState : nil)
        #if os(iOS)
        .sheet(isPresented: $isShowingControlPicker) {
            SiloControlTargetPickerView(request: nil, controller: siloControl)
        }
        #endif
        .task { await profileStore.refresh() }
    }
    #endif
}

private struct TopBarIconButton: View {
    let systemImage: String
    let accessibilityLabel: LocalizedStringResource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.siloOnSurface)
                .frame(width: SiloTheme.topBarIconHitSize, height: SiloTheme.topBarIconHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Profile menu opening the account actions (Requests, Watch Party, Settings,
/// Switch/Add Profile, Change Account, Sign Out). Uses native SwiftUI `Menu`
/// on every platform so iOS/iPadOS/Duo vertical toolbars and native overflow
/// menus handle grouping, compression, and presentation consistently.
struct ProfileAvatarMenu: View {
    @Environment(AppRouter.self) private var router
    let profile: UserProfile?
    /// Shows the profile name beside the avatar as a full-width row, for the
    /// Mac sidebar.
    var showsName = false
    /// Uses a standard `Label` suitable for native iOS `ToolbarItem`s and
    /// vertical-bar overflow menus.
    var usesToolbarLabel = false
    let onOpenSettings: () -> Void
    let onOpenRequests: () -> Void
    var onOpenWatchParty: (() -> Void)? = nil
    let onSwitchProfile: () -> Void
    let onSignOut: () -> Void
    private let directory = AccountDirectory.shared

    /// Capability-gated: the Requests row exists only when the server has
    /// the feature enabled (older servers 404 the probe and read as off).
    private var requestsEnabled: Bool {
        RequestsFeatureStore.shared.isEnabled
    }

    private var showsWatchParty: Bool {
        #if os(iOS) || os(tvOS)
        WatchPartyEntry.isAvailable
        #else
        false
        #endif
    }

    @ViewBuilder
    private var featureActions: some View {
        if requestsEnabled {
            Button {
                onOpenRequests()
            } label: {
                Label(.menuRequests, systemImage: "sparkles")
            }
        }
        #if os(iOS) || os(tvOS)
        if showsWatchParty {
            Button(
                WatchPartySession.shared.isEngaged
                    ? LocalizedStringResource.watchPartyMenuReturn
                    : .watchPartyMenuOpen,
                systemImage: "person.3"
            ) {
                if let onOpenWatchParty {
                    onOpenWatchParty()
                } else {
                    router.navigate(to: .watchParty)
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private var accountActions: some View {
        Button {
            onOpenSettings()
        } label: {
            Label(.menuSettings, systemImage: "gearshape")
        }
        if let profileRow {
            Button {
                choose(profileRow)
            } label: {
                Label(profileRow.title, systemImage: profileRow.systemImage)
            }
        }
        Button {
            router.showChangeAccount()
        } label: {
            Label(.menuChangeAccount, systemImage: "person.crop.circle.badge.checkmark")
        }
    }

    /// Switch Profile, Add Profile, or no row, by the open account's profile
    /// count and limit.
    private var profileRow: ProfileMenuRow? {
        ProfileMenuRow.row(for: directory.openAccount)
    }

    private func choose(_ row: ProfileMenuRow) {
        switch row {
        case .switchProfile: onSwitchProfile()
        case .addProfile: router.beginAddProfile()
        }
    }

    private var avatarSize: CGFloat {
        #if os(macOS)
        SiloTheme.macSidebarAvatarSize
        #else
        30
        #endif
    }

    private var avatarFill: Color {
        showsName ? .siloIconTile : .siloSurfaceVariant
    }

    /// The active server's name, plus the username when the server has more
    /// than one saved account.
    private var serverLine: String? {
        guard let server = ServerRegistry.shared.activeServer else { return nil }
        var parts = [server.displayName]
        if directory.accounts(onServer: server.id).count > 1,
           let selected = AccountScope.localAccountId(onServer: server.id),
           let username = directory.account(selected)?.username {
            parts.append(username)
        }
        return parts.joined(separator: " · ")
    }

    /// Who is signed in and where, for the menu's header: "profile · server",
    /// plus the username when the server has more than one saved account.
    private var menuTitle: String? {
        let profileName = profile?.name ?? AppLanguage.string(.topBarProfileFallback)
        let parts = [profileName, serverLine].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func titledSection<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if let menuTitle {
            Section(menuTitle, content: content)
        } else {
            Section(content: content)
        }
    }

    var body: some View {
        // Same order as Android's phone menu: Requests and Watch Party, then
        // the account actions, then Sign Out on its own. The header titles
        // whichever group comes first.
        Menu {
            if requestsEnabled || showsWatchParty {
                titledSection { featureActions }
                Section { accountActions }
            } else {
                titledSection { accountActions }
            }
            Section {
                Button(role: .destructive) {
                    onSignOut()
                } label: {
                    Label(.menuSignOut, systemImage: "rectangle.portrait.and.arrow.forward")
                }
            }
        } label: {
            if usesToolbarLabel {
                toolbarLabel
            } else {
                avatarLabel
            }
        }
        #if os(macOS)
        // The borderless style flattens a Mac menu label to bare text; the
        // plain button style keeps the avatar-and-name row.
        .menuStyle(.button)
        .buttonStyle(.plain)
        #elseif !os(iOS)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel(.menuProfileMenuLabel)
        .accessibilityValue(usesToolbarLabel ? (profile?.name ?? "") : "")
    }

    private var toolbarLabel: some View {
        Label(.menuProfileMenuLabel, systemImage: "person.crop.circle")
    }

    private var avatarLabel: some View {
        HStack(spacing: SiloTheme.smallPadding) {
            ProfileAvatarView(
                avatar: profile?.avatarEmoji,
                imageUrl: profile?.avatarImageUrl,
                name: profile?.name ?? "",
                size: avatarSize,
                backgroundColor: avatarFill
            )
            .frame(
                width: showsName ? nil : SiloTheme.topBarIconHitSize,
                height: SiloTheme.topBarIconHitSize
            )
            if showsName {
                Text(profile?.name ?? "")
                    .font(.siloHeadline)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .contentShape(Rectangle())
    }
}
