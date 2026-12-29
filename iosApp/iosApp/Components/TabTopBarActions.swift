import SwiftUI
import Nuke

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
}

extension View {
    /// Attaches Silo's standard global toolbar actions (Search, Remote, and
    /// native Profile menu) to an iOS root navigation bar. Standard `Label`
    /// titles and SF Symbols allow iOS 27.1+ to group, compress, and overflow
    /// these items natively across horizontal and vertical edge bars.
    func siloRootToolbar(
        showsSearch: Bool = true,
        isEnabled: Bool = true
    ) -> some View {
        modifier(SiloRootToolbarModifier(
            showsSearch: showsSearch,
            isEnabled: isEnabled,
            minimizesNavigationBar: true,
            hasLeadingAction: false,
            leadingAction: EmptyView()
        ))
    }

    /// Attaches Silo's global toolbar actions with an optional page-specific
    /// leading control grouped into the primary action pill (ahead of Search
    /// and Remote), keeping vertical edge bars compact and evenly spaced.
    func siloRootToolbar<LeadingAction: View>(
        minimizesNavigationBar: Bool = true,
        @ViewBuilder leadingAction: () -> LeadingAction
    ) -> some View {
        modifier(SiloRootToolbarModifier(
            showsSearch: true,
            isEnabled: true,
            minimizesNavigationBar: minimizesNavigationBar,
            hasLeadingAction: true,
            leadingAction: leadingAction()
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
        siloRootLeadingTitle(Text(title), subtitle: subtitle)
    }

    func siloRootLeadingTitle(
        _ title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil
    ) -> some View {
        siloRootLeadingTitle(Text(title), subtitle: subtitle)
    }

    private func siloRootLeadingTitle(_ title: Text, subtitle: LocalizedStringResource?) -> some View {
        navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    SiloRootLeadingTitleLabel(title: title, subtitle: subtitle)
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
                title
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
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

/// Keep the system menu in compact toolbars, including the overflow menu.
/// A regular iPad has room for larger, Dynamic Type-aware picker rows.
struct SectionToolbarMenu<Content: View>: View {
    let title: LocalizedStringResource
    let systemImage: String
    let usesAccessibilitySize: Bool
    @ViewBuilder let content: (_ close: @escaping () -> Void) -> Content

    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .title3) private var rowHeight = 54.0
    @ScaledMetric(relativeTo: .body) private var width = 320.0
    @State private var listHeight: CGFloat?
    @State private var isPresented = false

    var body: some View {
        let label = Label(title, systemImage: systemImage)
        if UIDevice.current.userInterfaceIdiom == .pad, sizeClass == .regular {
            let button = Button { isPresented = true } label: { label }
            if usesAccessibilitySize {
                button.sheet(isPresented: $isPresented) {
                    choices.presentationSizing(.form).presentationDragIndicator(.visible)
                }
            } else {
                button.popover(isPresented: $isPresented) {
                    choices
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            ceil(geometry.contentSize.height)
                        } action: { _, height in
                            if height > 0 { listHeight = height }
                        }
                        .frame(width: min(max(320, width), 380))
                        .frame(idealHeight: listHeight, maxHeight: listHeight)
                }
            }
        } else {
            Menu { content {} } label: { label }
                .menuOrder(.fixed)
        }
    }

    private var choices: some View {
        List {
            content { isPresented = false }
        }
        .listStyle(.plain)
        .labelStyle(.titleAndIcon)
        .font(.title3)
        .environment(\.defaultMinListRowHeight, max(48, rowHeight))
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
    @Environment(TabBarExpansionHost.self) private var tabBarHost: TabBarExpansionHost?
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    @State private var isShowingControlPicker = false
    private let profileStore = CurrentProfileStore.shared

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
                                open(.search, route: .search)
                            } label: {
                                Label(.topBarSearch, systemImage: "magnifyingglass")
                            }
                            .accessibilityIdentifier("toolbar.search")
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
                            onOpenSettings: { router.navigate(to: .settings) },
                            onOpenRequests: { open(.requests, route: .requestsHub) },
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
                    && (tabBarHost?.tabBarMinimizesOnScroll ?? true)
            )
            .sheet(isPresented: $isShowingControlPicker) {
                SiloControlTargetPickerView(request: nil, controller: siloControl)
            }
            // No-op once cached; covers a page shown before the session-level
            // load finished.
            .task { await profileStore.refresh() }
    }

    private func open(_ tab: AppTab, route: Route) {
        router.openRootPage(tab, route: route, sizeClass: horizontalSizeClass, tabBarPlacement: tabBarPlacement)
    }

    private var remoteToolbarControl: some View {
        Button {
            isShowingControlPicker = true
        } label: {
            Label(.castPickerRemoteControl,
                  systemImage: siloControl.remotePlaybackEngaged ? "appletvremote.gen4.fill" : "appletvremote.gen4")
        }
        .siloControlAccessibility(siloControl)
    }
}
#endif

#if os(iOS)
private extension AppRouter {
    /// Selects the page's sidebar row on an iPad that shows one, and pushes
    /// the page everywhere else.
    func openRootPage(
        _ tab: AppTab, route: Route,
        sizeClass: UserInterfaceSizeClass?, tabBarPlacement: TabBarPlacement?
    ) {
        if UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .regular && tabBarPlacement != .topBar {
            popToRoot(for: .app(tab))
            activeDestinationID = .app(tab)
        } else {
            navigate(to: route)
        }
    }
}

/// The toolbar's Profile menu for a root page that hides the navigation bar
/// and draws its own header.
struct HeaderProfileMenu: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.tabBarPlacement) private var tabBarPlacement
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private let profileStore = CurrentProfileStore.shared

    var body: some View {
        ProfileAvatarMenu(
            profile: profileStore.profile,
            onOpenSettings: { router.navigate(to: .settings) },
            onOpenRequests: {
                router.openRootPage(
                    .requests, route: .requestsHub,
                    sizeClass: horizontalSizeClass, tabBarPlacement: tabBarPlacement
                )
            },
            onSignOut: { router.signOutAndReset() }
        )
        .labelStyle(.iconOnly)
        .buttonStyle(CircleStyle())
        .siloGlass(in: Circle())
        .task { await profileStore.refresh() }
    }

    /// The whole circle takes the tap, not only the picture in it.
    private struct CircleStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .opacity(configuration.isPressed ? 0.6 : 1)
        }
    }
}

extension EnvironmentValues {
    @Entry var hasCalendarTab = true
}
#endif

/// The iOS toolbar popover and Mac sidebar menu share the same actions.
struct ProfileAvatarMenu: View {
    #if os(iOS)
    @Environment(\.hasCalendarTab) private var hasCalendarTab
    #endif
    @Environment(AppRouter.self) private var router
    let profile: UserProfile?
    #if os(iOS)
    @State private var isPresented = false
    /// The header was tapped. iOS drops a sheet presented while this menu is
    /// still closing, so the switcher opens once the menu is gone.
    @State private var opensSwitcherOnClose = false
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 40
    #endif
    let onOpenSettings: () -> Void
    let onOpenRequests: () -> Void
    let onSignOut: () -> Void
    private let directory = AccountDirectory.shared

    /// Capability-gated: the Requests row exists only when the server has
    /// the feature enabled (older servers 404 the probe and read as off).
    private var requestsEnabled: Bool {
        RequestsFeatureStore.shared.showsEntry
    }

    private var showsWatchParty: Bool {
        WatchPartyEntry.showsMenuEntry
    }

    /// Whether the menu has a group above the account's own actions.
    private var showsFeatures: Bool {
        #if os(iOS)
        return !hasCalendarTab || requestsEnabled || showsWatchParty
        #else
        return requestsEnabled || showsWatchParty || LiveTVFeatureStore.shared.isEnabled
        #endif
    }

    private func menuButton(
        _ title: LocalizedStringResource, systemImage: String,
        role: ButtonRole? = nil, action: @escaping () -> Void
    ) -> some View {
        Button(role: role) {
            #if os(iOS)
            isPresented = false
            #endif
            action()
        } label: {
            #if os(iOS)
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            #else
            Label(title, systemImage: systemImage)
            #endif
        }
        .accessibilityIdentifier(title.key)
    }

    @ViewBuilder
    private var featureActions: some View {
        #if os(iOS)
        // Live always has its own tab here.
        if !hasCalendarTab {
            menuButton(.topBarCalendar, systemImage: "calendar") { router.navigate(to: .calendar) }
        }
        #else
        if LiveTVFeatureStore.shared.isEnabled {
            menuButton(.tvTitle, systemImage: "tv") { router.navigate(to: .liveTV) }
        }
        #endif
        if requestsEnabled {
            menuButton(.menuRequests, systemImage: "sparkles", action: onOpenRequests)
        }
        if showsWatchParty {
            menuButton(
                WatchPartySession.shared.isEngaged ? .watchPartyMenuReturn : .watchPartyMenuOpen,
                systemImage: "person.3"
            ) {
                router.navigate(to: .watchParty)
            }
        }
    }

    @ViewBuilder
    private var accountActions: some View {
        menuButton(.menuSettings, systemImage: "gearshape", action: onOpenSettings)
        #if os(macOS)
        // A system menu's header can't be pressed, so the switcher has a row.
        menuButton(.menuSwitchProfileOrAccount, systemImage: "person.2") {
            router.isProfileSwitcherPresented = true
        }
        #endif
    }

    private var signOut: some View {
        menuButton(.menuSignOut, systemImage: "rectangle.portrait.and.arrow.forward",
                   role: .destructive, action: onSignOut)
    }

    private var avatarSize: CGFloat {
        #if os(macOS)
        SiloTheme.macSidebarAvatarSize
        #else
        30
        #endif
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

    private var profileName: String {
        profile?.name ?? AppLanguage.string(.topBarProfileFallback)
    }

    #if os(iOS)
    var body: some View {
        Button { isPresented = true } label: {
            Label {
                Text(.menuProfileMenuLabel)
            } icon: {
                ToolbarProfileAvatarIcon(profile: profile, size: avatarSize, backgroundColor: .siloSurfaceVariant)
            }
        }
        .accessibilityValue(profileName)
        .accessibilityIdentifier("toolbar.profile")
        .popover(isPresented: $isPresented) {
            ViewThatFits(in: .vertical) {
                menuContent.fixedSize(horizontal: false, vertical: true)
                ScrollView { menuContent }
            }
            .frame(idealWidth: 300, maxWidth: 340)
            .presentationCompactAdaptation(.popover)
            .onDisappear {
                guard opensSwitcherOnClose else { return }
                opensSwitcherOnClose = false
                // The session can end while the menu closes.
                guard router.authState == .authenticated else { return }
                router.isProfileSwitcherPresented = true
            }
        }
    }

    /// Who is watching, and the way to change it.
    private var switcherButton: some View {
        Button {
            opensSwitcherOnClose = true
            // The menu's closing animation takes over a second to settle, long
            // after it looks closed, and the switcher would wait for all of it.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { isPresented = false }
        } label: {
            HStack(spacing: 12) {
                ProfileAvatarView(
                    avatar: profile?.avatarEmoji, imageUrl: profile?.avatarImageUrl,
                    name: profileName, size: iconWidth
                )
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profileName).font(.headline)
                    if let serverLine, !serverLine.isEmpty {
                        Text(serverLine).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text(.menuSwitchProfileOrAccount))
    }

    private var menuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            switcherButton
            Divider().padding(.vertical, 4)
            if showsFeatures {
                featureActions
                Divider().padding(.vertical, 4)
            }
            accountActions
            Divider().padding(.vertical, 4)
            signOut.foregroundStyle(.red)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
    #else
    var body: some View {
        let title = [profileName, serverLine].compactMap { $0 }.joined(separator: " · ")
        Menu {
            if showsFeatures {
                Section(title) { featureActions }
                Section { accountActions }
            } else {
                Section(title) { accountActions }
            }
            Section { signOut }
        } label: {
            avatarLabel
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel(.menuProfileMenuLabel)
    }

    /// The avatar and name as a full-width row in the Mac sidebar.
    private var avatarLabel: some View {
        HStack(spacing: SiloTheme.smallPadding) {
            ProfileAvatarView(
                avatar: profile?.avatarEmoji,
                imageUrl: profile?.avatarImageUrl,
                name: profile?.name ?? "",
                size: avatarSize,
                backgroundColor: .siloIconTile
            )
            .frame(height: SiloTheme.topBarIconHitSize)
            Text(profile?.name ?? "")
                .font(.siloHeadline)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
    #endif
}

#if os(iOS)
/// The profile picture as a toolbar `Label` icon. A toolbar draws its icon
/// as a template image, which turns a photo into a solid tinted shape, so
/// this draws the avatar into a bitmap and hands it over with its original
/// colors.
private struct ToolbarProfileAvatarIcon: View {
    let profile: UserProfile?
    let size: CGFloat
    let backgroundColor: Color
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var icon: UIImage?
    /// The last load failed on a transient error after its retries, so the
    /// app becoming active should load again.
    @State private var awaitsActivation = false
    @State private var activationAttempt = 0

    private struct LoadID: Hashable {
        let key: RenderKey
        let activationAttempt: Int
    }

    private struct RenderKey: Hashable {
        let imageURL: String?
        let avatar: String?
        let name: String
        let colorScheme: ColorScheme
        let scale: CGFloat
    }

    private var renderKey: RenderKey {
        RenderKey(
            imageURL: ProfileAvatarView.resolvedImageURL(
                avatar: profile?.avatarEmoji,
                imageUrl: profile?.avatarImageUrl
            ),
            avatar: profile?.avatarEmoji,
            name: profile?.name ?? "",
            colorScheme: colorScheme,
            scale: displayScale
        )
    }

    var body: some View {
        Group {
            if let icon {
                Image(uiImage: icon)
                    .renderingMode(.original)
            } else {
                Image(systemName: "person.crop.circle")
            }
        }
        .task(id: LoadID(key: renderKey, activationAttempt: activationAttempt)) {
            await render(renderKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            guard awaitsActivation else { return }
            awaitsActivation = false
            activationAttempt += 1
        }
    }

    private func render(_ key: RenderKey) async {
        awaitsActivation = false
        let request = key.imageURL
            .flatMap(URL.init(string:))
            .flatMap {
                PosterImageCache.displayRequest(
                    url: $0,
                    pointSize: CGSize(width: size, height: size),
                    scale: key.scale
                )
            }
        // A cached picture draws at once, so a profile refresh doesn't flash
        // the initial.
        if let request, let cached = ImagePipeline.shared.cache[request]?.image {
            icon = drawn(photo: cached, key: key)
            return
        }
        // The initial or emoji first, so the button never sits empty while
        // the picture loads.
        icon = drawn(photo: nil, key: key)
        guard let request else { return }
        // Transient failures retry on `AsyncImageView`'s schedule while the
        // fallback stays up; permanent ones (401, 404, 429) stop here.
        var backoff = ArtworkRetryBackoff()
        while true {
            do {
                let photo = try await ImagePipeline.shared.image(for: request)
                guard !Task.isCancelled else { return }
                icon = drawn(photo: photo, key: key)
                return
            } catch {
                guard !Task.isCancelled else { return }
                guard let delay = backoff.delay(afterFailure: error) else {
                    awaitsActivation = ArtworkRetryPolicy.isRetryable(error)
                    return
                }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func drawn(photo: UIImage?, key: RenderKey) -> UIImage? {
        let content = ZStack {
            if let photo {
                Image(uiImage: photo)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                // The initial, or the emoji when the avatar is one. An image
                // avatar is left out so the view doesn't try to load it.
                ProfileAvatarView(
                    avatar: key.imageURL == nil ? key.avatar : nil,
                    name: key.name,
                    size: size,
                    backgroundColor: backgroundColor
                )
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .environment(\.colorScheme, key.colorScheme)

        let renderer = ImageRenderer(content: content)
        renderer.scale = key.scale
        // On the UIImage itself: the toolbar turns the menu into a UIKit bar
        // item, which drops SwiftUI's `renderingMode(.original)`.
        return renderer.uiImage?.withRenderingMode(.alwaysOriginal)
    }
}
#endif
