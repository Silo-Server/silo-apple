#if os(iOS)
import CarPlay
import Nuke
import UIKit

extension Notification.Name {
    static let carPlayProfileSelected = Notification.Name("carPlayProfileSelected")
}

/// Drives one CarPlay connection. Tabs, as audiobook apps lay them out:
/// Home (the library's rows as cover strips), Library (Search, A–Z, Authors,
/// Series, Collections), Downloads, and Libraries when there is more than one
/// audiobook library to choose from. Now Playing adds chapters, speed and book
/// actions (`CarPlayNowPlaying`).
///
/// Deep lists share their screen with paging so a book and its playback
/// controls fit within CarPlay’s five screens.
@MainActor
final class CarPlayController: NSObject {
    let interfaceController: CPInterfaceController
    let displayScale: CGFloat
    private let store = AudioPlaybackStore.shared
    private var player: AudioPlayerViewModel { store.player }
    private lazy var nowPlaying = CarPlayNowPlaying(
        interfaceController: interfaceController,
        player: player,
        onHomeContentChanged: { [weak self] in
            guard let self, self.isConnected, self.shownState == .authenticated else { return }
            self.home?.invalidate()
            if self.tabBar?.selectedTemplate === self.home?.template {
                self.home?.load(self.currentLibrary)
            }
        }
    )

    private let loading = CarPlayBookLoading()
    private var isConnected = false
    /// The account and profile the current screens were built for.
    private var builtIdentity: AccountScope?
    /// Incremented whenever the active scope changes or screens rebuild,
    /// immediately invalidating rows and loads from the previous scope.
    private var scopeGeneration = 0
    /// The root the screens show now: built for a signed-in profile, or a
    /// message for a session without one.
    private var shownState: AppRouter.AuthState?
    /// The one rebuild in flight. A newer trigger replaces it.
    private var rebuildTask: Task<Void, Never>?
    private var librariesTask: Task<Void, Never>?
    /// Whether the library list has been read since the tabs were built.
    private var librariesLoaded = false
    /// The first downloaded book the Downloads tab lists, for paging.
    private var downloadsOffset = 0
    private var notificationObservers: [NSObjectProtocol] = []
    private var playerObservation: CarPlayObservation<PlayerSnapshot>?

    private var tabBar: CPTabBarTemplate?
    private var home: CarPlayHomeTab?
    private var libraryTab: CarPlayLibraryTab?
    private var downloadsTemplate: CPListTemplate?
    private var librariesTemplate: CPListTemplate?
    private var libraries: [Library] = []
    private var currentLibrary: Library?
    /// Every book row on screen, to mark the one playing.
    private let bookItems = NSHashTable<CPListItem>.weakObjects()

    /// How long a tapped row shows its spinner before CarPlay gets control
    /// back, while a slow start carries on.
    private static let rowSpinnerLimit: Duration = .seconds(12)
    /// How old Home's rows may get before choosing the tab reloads them.
    private static let homeRefreshInterval: TimeInterval = 120

    init(interfaceController: CPInterfaceController, displayScale: CGFloat) {
        self.interfaceController = interfaceController
        self.displayScale = displayScale
    }

    // MARK: - Connection

    func connect() {
        isConnected = true
        SessionBootstrap.shared.isCarPlayConnected = true
        LocalRouteController.shared.sceneDidBecomeActive()
        nowPlaying.connect()
        let loading = CPListTemplate(title: "Silo", sections: []) // i18n-ignore: product name
        CarPlayTemplates.showLoading(loading)
        CarPlayTemplates.setRoot(loading, on: interfaceController)
        observeIdentity()
        observePlayer()
        rebuild(after: .zero)
    }

    func disconnect() {
        isConnected = false
        SessionBootstrap.shared.isCarPlayConnected = false
        SessionBootstrap.shared.isCarPlayAuthenticated = false
        scopeGeneration += 1
        rebuildTask?.cancel()
        librariesTask?.cancel()
        librariesTask = nil
        playerObservation?.cancel()
        playerObservation = nil
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
        notificationObservers = []
        loading.clear()
        nowPlaying.disconnect()
        let phoneInUse = UIApplication.shared.connectedScenes.contains {
            $0 is UIWindowScene && $0.activationState == .foregroundActive
        }
        if !phoneInUse {
            LocalRouteController.shared.sceneDidEnterBackground()
        }
        startAwayIntervalIfUnused()
    }

    /// Scope identity currently displayed by CarPlay tabs and pushed lists.
    var activeScope: AccountScope? { builtIdentity }
    var activeScopeGeneration: Int { scopeGeneration }

    func isActiveScope(_ scope: AccountScope?, generation: Int) -> Bool {
        isConnected
            && shownState == .authenticated
            && scopeGeneration == generation
            && builtIdentity == scope
            && AccountScope.current == scope
            && scope != nil
    }

    // MARK: - Root

    /// Rebuilds the screens for the session as it stands, after `delay`.
    /// Every trigger (connecting, an identity change, an expired session)
    /// goes through here, so only the newest rebuild runs.
    private func rebuild(after delay: Duration) {
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            // The first scene to connect restores the session; CarPlay may be
            // that scene, with no phone window yet. Always await bootstrap
            // before reading session state so an early defaults notification
            // cannot cancel and skip launch restore.
            _ = await SessionBootstrap.shared.localResolution(applyingAwayTimeout: false)
            guard !Task.isCancelled else { return }
            await self?.rebuildRoot()
        }
    }

    private func rebuildRoot() async {
        guard isConnected else { return }
        // A server switch publishes its destination before the token store
        // commits it; reading the session before then could retarget mid-way.
        guard await HTTPClient.shared.waitForRequestDispatchOpen(), isConnected, !Task.isCancelled else { return }
        let local = await RestoredSessionAuthResolver.currentLocal()
        guard isConnected, !Task.isCancelled else { return }
        let currentScope = AccountScope.current
        var state = local.state
        // The phone's away timeout ran out and nothing is playing: the
        // profile must be chosen again, as the phone will ask when it opens.
        if state == .authenticated,
           ProfileLaunchPreferences.shared.awayTimeoutExpired(
               hasProfile: AuthService.shared.profileId != nil,
               isPlaying: player.isPlaying
           ) {
            state = .needsProfile
        }
        LocalRouteController.shared.update(
            activeServer: ServerRegistry.shared.activeServer,
            isSignedIn: state == .authenticated
        )
        scopeGeneration += 1
        builtIdentity = currentScope
        switch state {
        case .authenticated:
            // Downloads belong to the profile; a car-only launch loads them here.
            _ = await DownloadManager.shared.activateScopeIfNeeded()
            guard isConnected, !Task.isCancelled, AccountScope.current == currentScope else { return }
            showTabs()
        case .needsProfile:
            // Close any paused, starting, or still-closing book from the
            // locked-out profile so remote or steering-wheel Play cannot resume
            // it and bypass the profile lock.
            if store.hasActiveOrPendingPlayback { await store.close() }
            guard isConnected, !Task.isCancelled else { return }
            guard let scope = currentScope, let owner = local.restoredAccount,
                  owner.localAccountId == scope.localAccountId, owner.serverId == scope.serverId else {
                showMessage(AppLanguage.string(.errorAuthenticationRequired), for: state)
                return
            }
            clearTabs(for: state)
            let list = CPListTemplate(title: AppLanguage.string(.settingsProfilePrefsChooseProfile), sections: [])
            installAccountButton(on: list)
            CarPlayTemplates.setRoot(list, on: interfaceController)
            loadProfiles(in: list, scope: scope, generation: scopeGeneration)
        default:
            // Signed out, or the server or account is gone: the book that was
            // playing belonged to it.
            if store.hasActiveOrPendingPlayback { await store.close() }
            guard isConnected, !Task.isCancelled else { return }
            showMessage(AppLanguage.string(.errorAuthenticationRequired), for: state)
        }
    }

    private func clearTabs(for state: AppRouter.AuthState) {
        SessionBootstrap.shared.isCarPlayAuthenticated = false
        librariesTask?.cancel()
        librariesTask = nil
        shownState = state
        tabBar = nil
        home = nil
        libraryTab = nil
        downloadsTemplate = nil
        librariesTemplate = nil
    }

    private func showMessage(_ message: String, for state: AppRouter.AuthState) {
        clearTabs(for: state)
        let template = CPListTemplate(title: "Silo", sections: []) // i18n-ignore: product name
        template.emptyViewTitleVariants = [message]
        CarPlayTemplates.setRoot(template, on: interfaceController)
    }

    private func showTabs() {
        let home = CarPlayHomeTab(controller: self)
        let libraryTab = CarPlayLibraryTab(controller: self)
        let downloads = Self.tabTemplate(title: AppLanguage.string(.tabDownloads), systemImage: "arrow.down.circle.fill")
        let tabs = CPTabBarTemplate(templates: [home.template, libraryTab.template, downloads])
        for template in [home.template, libraryTab.template, downloads] {
            installAccountButton(on: template)
        }
        tabs.delegate = self
        self.home = home
        self.libraryTab = libraryTab
        downloadsTemplate = downloads
        librariesTemplate = nil
        tabBar = tabs
        shownState = .authenticated
        SessionBootstrap.shared.isCarPlayAuthenticated = true
        // Browsing authenticated CarPlay tabs is active use of the profile, so
        // hold any non-expired away interval that started when the phone went
        // to background.
        ProfileLaunchPreferences.shared.holdAwayInterval()
        librariesLoaded = false
        downloadsOffset = 0
        CarPlayTemplates.showLoading(home.template)
        CarPlayTemplates.showLoading(libraryTab.template)
        CarPlayTemplates.setRoot(tabs, on: interfaceController)
        reloadDownloads()
        loadLibraries()
    }

    private var switchingAccount = false

    private func installAccountButton(on template: CPListTemplate) {
        let scope = builtIdentity
        let generation = scopeGeneration
        guard let icon = UIImage(systemName: "person.crop.circle") else { return }
        template.trailingNavigationBarButtons = [CPBarButton(image: icon) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let scope, self.ownsPicker(scope, generation: generation) else { return }
                self.showAccounts(scope: scope, generation: generation)
            }
        }]
    }

    func showAccounts(scope: AccountScope, generation: Int) {
        guard ownsPicker(scope, generation: generation) else { return }
        let directory = AccountDirectory.shared
        directory.reload()
        let servers = ChangeAccountList.servers(
            ServerRegistry.shared.sortedEntries, accounts: directory.accounts, openAccountId: scope.localAccountId
        )
        let rows = CarPlayAccountRow.rows(servers: servers, profileId: shownState == .authenticated ? scope.profileId : nil)
        let list = CPListTemplate(title: AppLanguage.string(.accountsChangeAccountNavigationTitle), sections: [])
        showAccountsPage(rows, offset: 0, in: list, scope: scope, generation: generation)
        CarPlayTemplates.push(list, on: interfaceController)
    }

    private func showAccountsPage(
        _ rows: [CarPlayAccountRow], offset: Int, in list: CPListTemplate, scope: AccountScope, generation: Int
    ) {
        let window = CarPlayLibraryModel.window(count: rows.count, offset: offset, maximumItemCount: CPListTemplate.maximumItemCount)
        var items = rows[window.range].map { entry in
            let row = entry.account
            let detail = row.isCurrent
                ? [AppLanguage.string(.menuSwitchProfile), entry.serverName].joined(separator: " · ")
                : entry.serverName
            let item = CPListItem(
                text: entry.title, detailText: detail,
                image: UIImage(systemName: row.isCurrent ? "checkmark.circle.fill" : "person.crop.circle")
            )
            if row.isCurrent { item.accessoryType = .disclosureIndicator }
            item.handler = { [weak self, weak list] _, completion in
                MainActor.assumeIsolated {
                    guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                    if row.isCurrent, self.shownState == .needsProfile {
                        CarPlayTemplates.pop(on: self.interfaceController)
                    } else if row.isCurrent {
                        self.loadProfiles(in: list, scope: scope, generation: generation)
                    } else {
                        self.switchAccount(to: row, scope: scope, generation: generation)
                    }
                }
                completion()
            }
            return item
        }
        if let next = window.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self, weak list] completion in
                defer { completion() }
                guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                self.showAccountsPage(rows, offset: next, in: list, scope: scope, generation: generation)
            })
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: list, emptyTitle: AppLanguage.string(.errorAuthenticationRequired))
    }

    private func switchAccount(to row: ChangeAccountRow, scope: AccountScope, generation: Int) {
        guard !switchingAccount else { return }
        switchingAccount = true
        Task { @MainActor in
            defer { switchingAccount = false }
            guard ownsPicker(scope, generation: generation) else { return }
            do {
                // A saved account can have expired since the list was drawn.
                guard try AccountStore.shared.account(row.id, onServer: row.serverId)?.isSignedIn == true else {
                    throw AccountSwitchError.accountUnavailable
                }
                if store.hasActiveOrPendingPlayback { await store.close() }
                guard ownsPicker(scope, generation: generation) else { return }
                try await AccountSessions.switchTo(account: row.id, onServer: row.serverId)
                guard AuthService.shared.openAccount?.localAccountId == row.id else {
                    throw AccountSwitchError.accountUnavailable
                }
                // Keep the phone on its picker while CarPlay offers the same profiles.
                NotificationCenter.default.post(name: .siloProfileSelectionRequired, object: nil)
            } catch {
                // The server can have changed before the destination account
                // failed to open. Leave both scenes on the destination picker.
                let changedServer = scope.serverId != row.serverId && ServerRegistry.shared.activeServerId == row.serverId
                if changedServer, AuthService.shared.profileId == nil {
                    NotificationCenter.default.post(name: .siloProfileSelectionRequired, object: row.serverId)
                    if isConnected { rebuild(after: .zero) }
                }
                if isConnected, !(error is CancellationError) || changedServer {
                    let message = changedServer ? AccountSwitchError.accountUnavailable.localizedDescription : error.localizedDescription
                    CarPlayTemplates.showAlert(message, on: interfaceController)
                }
            }
            identityMayHaveChanged()
        }
    }

    private func ownsPicker(_ scope: AccountScope, generation: Int) -> Bool {
        isConnected && (shownState == .authenticated || shownState == .needsProfile)
            && scopeGeneration == generation && builtIdentity == scope && AccountScope.current == scope
    }

    private func loadProfiles(in list: CPListTemplate, scope: AccountScope, generation: Int) {
        CarPlayTemplates.showLoading(list)
        Task { [weak self, weak list] in
            guard let owner = await TokenStore.shared.refreshAccountIdentity(),
                  owner.serverId == scope.serverId, owner.localAccountId == scope.localAccountId,
                  self?.ownsPicker(scope, generation: generation) == true else { return }
            do {
                let profiles = try await AuthService.shared.getProfiles()
                guard await TokenStore.shared.refreshAccountIdentity() == owner,
                      let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                self.showProfiles(profiles, offset: 0, in: list, scope: scope, generation: generation, owner: owner)
            } catch {
                guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                CarPlayTemplates.showFailure(list) { [weak self, weak list] in
                    guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                    self.loadProfiles(in: list, scope: scope, generation: generation)
                }
            }
        }
    }

    private func showProfiles(
        _ profiles: [UserProfile], offset: Int, in list: CPListTemplate,
        scope: AccountScope, generation: Int, owner: RefreshAccountIdentity
    ) {
        let window = CarPlayLibraryModel.window(count: profiles.count, offset: offset,
                                                maximumItemCount: CPListTemplate.maximumItemCount)
        var items = profiles[window.range].map { profile in
            let current = shownState == .authenticated && profile.id == scope.profileId
            return CarPlayTemplates.profileItem(profile, current: current) { [weak self, weak list] in
                guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                if current {
                    CarPlayTemplates.pop(on: self.interfaceController)
                } else {
                    self.selectProfile(profile, in: list, scope: scope, generation: generation, owner: owner)
                }
            }
        }
        if let next = window.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self, weak list] completion in
                defer { completion() }
                guard let self, let list, self.ownsPicker(scope, generation: generation) else { return }
                self.showProfiles(profiles, offset: next, in: list, scope: scope, generation: generation, owner: owner)
            })
        }
        let header = shownState == .authenticated ? AppLanguage.string(.menuSwitchProfile) : nil
        CarPlayTemplates.show([CPListSection(items: items, header: header, sectionIndexTitle: nil)],
                              in: list, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }

    private func selectProfile(
        _ profile: UserProfile, in list: CPListTemplate, scope: AccountScope, generation: Int, owner: RefreshAccountIdentity
    ) {
        guard !switchingAccount, !profile.hasPin else { return }
        switchingAccount = true
        Task { @MainActor in
            defer { switchingAccount = false }
            var closedPrevious = false
            do {
                // A PIN may have been added while this list was on screen.
                let fresh = try await AuthService.shared.getProfiles()
                guard await TokenStore.shared.refreshAccountIdentity() == owner,
                      ownsPicker(scope, generation: generation), interfaceController.topTemplate === list else { return }
                guard let target = fresh.first(where: { $0.id == profile.id }), !target.hasPin else {
                    showProfiles(fresh, offset: 0, in: list, scope: scope, generation: generation, owner: owner)
                    return
                }
                if store.hasActiveOrPendingPlayback { await store.close() }
                guard ownsPicker(scope, generation: generation) else { return }
                if let previous = scope.profileId {
                    guard await AuthService.shared.beginExplicitProfileSelection(
                        expectedProfileID: previous, pickerAccount: owner
                    ) else {
                        throw ProfileTransitionError.identityChanged
                    }
                    closedPrevious = true
                    NotificationCenter.default.post(name: .siloProfileSelectionRequired, object: nil)
                }
                try await AuthService.shared.selectProfile(profileId: target.id, requiresPIN: target.hasPin,
                                                           pickerAccount: owner)
                guard let selected = AccountScope.current, selected.serverId == scope.serverId,
                      selected.localAccountId == scope.localAccountId, selected.profileId == target.id else { return }
                NotificationCenter.default.post(name: .carPlayProfileSelected, object: selected)
                if isConnected { rebuild(after: .zero) }
                Task { await PlayerSettings.shared.refreshFromServer() }
            } catch {
                guard await TokenStore.shared.refreshAccountIdentity() == owner, isConnected,
                      let current = AccountScope.current,
                      current.serverId == scope.serverId, current.localAccountId == scope.localAccountId,
                      current.profileId == (closedPrevious ? nil : scope.profileId) else { return }
                CarPlayTemplates.showAlert(error.localizedDescription, on: interfaceController)
            }
        }
    }

    static func tabTemplate(title: String, systemImage: String) -> CPListTemplate {
        let template = CPListTemplate(title: title, sections: [])
        template.tabTitle = title
        template.tabImage = UIImage(systemName: systemImage)
        return template
    }

    // MARK: - Libraries

    /// The profile's books libraries with audiobooks. CarPlay lists them
    /// whether or not the profile turned on the phone's experimental "Show
    /// Audiobooks" setting: audiobooks are all CarPlay plays.
    func loadLibraries() {
        librariesTask?.cancel()
        let expectedScope = builtIdentity
        let generation = scopeGeneration
        librariesTask = Task { [weak self] in
            let response = try? await StartupContentPrefetcher.fetchUserLibraries(reusingRecent: false)
            guard let self, !Task.isCancelled, self.isActiveScope(expectedScope, generation: generation) else { return }
            guard let response else {
                // Offline at connect: Home still offers a downloaded Resume
                // book alongside Retry; Library offers Retry.
                let retry: @MainActor () -> Void = { [weak self] in self?.retryLibraries() }
                self.home?.showUnreachable(retry: retry)
                if let libraryTab = self.libraryTab { CarPlayTemplates.showFailure(libraryTab.template, retry: retry) }
                return
            }
            self.librariesLoaded = true
            self.libraries = response.libraries.filter(\.isAudiobookLibrary)
            self.currentLibrary = CarPlayLibraryChoice.current(in: self.libraries, for: HTTPRequestIdentity.activeProfile())
            self.showLibrary()
            self.updateLibrariesTab()
        }
    }

    private func retryLibraries() {
        if let home { CarPlayTemplates.showLoading(home.template) }
        if let libraryTab { CarPlayTemplates.showLoading(libraryTab.template) }
        loadLibraries()
    }

    private func showLibrary() {
        home?.load(currentLibrary)
        libraryTab?.show(currentLibrary)
    }

    /// A fourth tab to switch libraries, only while there is a choice.
    private func updateLibrariesTab() {
        guard let tabBar, let home, let libraryTab, let downloadsTemplate else { return }
        var templates: [CPTemplate] = [home.template, libraryTab.template, downloadsTemplate]
        if libraries.count > 1 {
            let template = librariesTemplate ?? Self.tabTemplate(
                title: AppLanguage.string(.libraryLibraries),
                systemImage: "square.stack.fill"
            )
            installAccountButton(on: template)
            librariesTemplate = template
            let checkmark = UIImage(systemName: "checkmark")
            let expectedScope = builtIdentity
            let expectedGeneration = scopeGeneration
            template.updateSections([CPListSection(items: libraries.prefix(CPListTemplate.maximumItemCount).map { library in
                let isCurrent = library.id == currentLibrary?.id
                let item = CPListItem(
                    text: library.name, detailText: nil, image: nil,
                    accessoryImage: isCurrent ? checkmark : nil, accessoryType: .none
                )
                item.handler = { [weak self] _, completion in
                    MainActor.assumeIsolated {
                        guard let self, self.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
                        self.choose(library)
                    }
                    completion()
                }
                return item
            })])
            templates.append(template)
        } else {
            librariesTemplate = nil
        }
        templates = Array(templates.prefix(max(1, CPTabBarTemplate.maximumTabCount)))
        if tabBar.templates.count != templates.count {
            tabBar.updateTemplates(templates)
        }
    }

    private func choose(_ library: Library) {
        guard library.id != currentLibrary?.id else { return }
        CarPlayLibraryChoice.choose(library, for: HTTPRequestIdentity.activeProfile())
        currentLibrary = library
        showLibrary()
        updateLibrariesTab()
        if let home { tabBar?.select(home.template) }
    }

    // MARK: - Downloads

    /// Downloaded audiobooks with the progress kept on this device. When
    /// they outnumber the car's rows, "More" moves to the next ones and wraps
    /// back to the first.
    private func reloadDownloads() {
        guard let downloadsTemplate else { return }
        let downloads = DownloadManager.shared
        let rows = CarPlayLibraryModel.downloadRows(
            downloads.audiobookRecords,
            posterURL: { downloads.posterImageURL(for: $0) },
            localProgress: { record in
                downloads.localProgress(forMediaItemId: record.contentId).map { ($0.position, $0.duration) }
            },
            locale: AppLanguage.formattingLocale
        )
        let window = CarPlayLibraryModel.window(
            count: rows.count,
            offset: downloadsOffset,
            maximumItemCount: CPListTemplate.maximumItemCount
        )
        downloadsOffset = window.range.lowerBound
        var items = rows[window.range].map(bookItem)
        if let next = window.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                self?.downloadsOffset = next
                self?.reloadDownloads()
                completion()
            })
        }
        CarPlayTemplates.show(
            [CPListSection(items: items)],
            in: downloadsTemplate,
            emptyTitle: AppLanguage.string(.downloadsManagerEmptyTitle)
        )
    }

    // MARK: - Rows

    /// A book row that opens its details, with cover, progress and the playing
    /// mark. Captures the owning scope at creation time so rows left on screen
    /// during a profile or account switch cannot start playback under the new
    /// identity.
    func bookItem(_ row: CarPlayBookRow) -> CPListItem {
        let expectedScope = builtIdentity
        let expectedGeneration = scopeGeneration
        let item = CPListItem(text: row.title, detailText: row.detail)
        item.userInfo = row
        if let progress = row.progress {
            item.playbackProgress = CGFloat(progress)
        }
        item.isPlaying = row.isPlaying(player.context) && player.isPlaying
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                guard let self else { return completion() }
                self.showBook(
                    row,
                    expectedScope: expectedScope,
                    expectedGeneration: expectedGeneration,
                    completion: completion
                )
            }
        }
        bookItems.add(item)
        loadArtwork(row.artworkURL, into: item)
        return item
    }

    func loadArtwork(_ url: URL?, into item: CPListItem) {
        guard let url,
              let request = PosterImageCache.displayRequest(
                  url: url,
                  pointSize: CPListItem.maximumImageSize,
                  scale: displayScale
              ) else { return }
        Task { [weak item] in
            guard let image = try? await ImagePipeline.shared.image(for: request) else { return }
            item?.setImage(CarPlayCover.squared(image))
        }
    }

    func showBook(
        _ row: CarPlayBookRow,
        expectedScope: AccountScope?,
        expectedGeneration: Int,
        completion: @escaping () -> Void
    ) {
        defer { completion() }
        guard isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        let template = CarPlayTemplates.bookDetail(row) { [weak self] action, finish in
            guard let self else { return finish() }
            self.play(row, selection: .list(action), expectedScope: expectedScope,
                      expectedGeneration: expectedGeneration, completion: finish)
        }
        installAccountButton(on: template)
        if let cover = template.sections.first?.items.first as? CPListItem {
            loadArtwork(row.artworkURL, into: cover)
        }
        CarPlayTemplates.push(template, on: interfaceController)
    }

    // MARK: - Playback

    /// Plays `row` and calls `completion` once: when the book plays or
    /// fails, or after the spinner limit, whichever comes first.
    private func play(
        _ row: CarPlayBookRow,
        selection: CarPlayBookLoading.Selection,
        expectedScope scope: AccountScope?,
        expectedGeneration generation: Int,
        completion: @escaping () -> Void
    ) {
        guard isActiveScope(scope, generation: generation) else {
            return completion()
        }
        let restore = loading.begin(selection)
        let finish = CompletionOnce(completion)
        Task { @MainActor in
            try? await Task.sleep(for: Self.rowSpinnerLimit)
            finish()
        }
        Task { @MainActor [weak self] in
            await self?.play(row, expectedScope: scope, expectedGeneration: generation)
            restore()
            finish()
        }
    }

    private func play(
        _ row: CarPlayBookRow,
        expectedScope: AccountScope?,
        expectedGeneration: Int
    ) async {
        guard !switchingAccount, let detail = interfaceController.topTemplate,
              let expectedScope, isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        guard let auth = await TokenStore.shared.captureOrdinaryRequestAuth(),
              auth.account.serverId == expectedScope.serverId,
              auth.account.localAccountId == expectedScope.localAccountId,
              auth.profileId == expectedScope.profileId else {
            return
        }
        guard !switchingAccount, isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        // Overlap the first stream's capability request with the book lookup.
        // The player joins the same request or uses its cached result. Leave
        // downloads free to open offline and let playback handle any failure.
        if row.editionId.flatMap({ DownloadManager.shared.record(forContentId: $0, in: expectedScope) }) == nil {
            Task {
                guard AccountScope.current == expectedScope else { return }
                _ = try? await PlaybackV3CapabilityGate.shared.requireNeutralProtocolV3()
            }
        }
        // A row can stand for a book that doesn't name its audiobook; the
        // book does. Its own ID never goes to the player.
        let editionId: String
        if let known = row.editionId {
            editionId = known
        } else {
            do {
                editionId = try await BookPlayback.editionId(ofBook: row.contentId, libraryId: row.libraryId)
            } catch {
                guard interfaceController.topTemplate === detail,
                      isActiveScope(expectedScope, generation: expectedGeneration) else { return }
                let state = error is BookPlaybackError
                    ? ErrorState(statusCode: nil, message: AppLanguage.string(.audiobookErrorNoPlayableTrack))
                    : ErrorState(error)
                CarPlayTemplates.showAlert(CarPlayTemplates.playbackFailureMessage(state), on: interfaceController)
                return
            }
            guard AccountScope.current == expectedScope, interfaceController.topTemplate === detail,
                  isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        }
        let outcome = await store.start(
            contentId: editionId,
            libraryId: row.libraryId,
            preview: AudioPlaybackPreview(
                contentId: editionId,
                title: row.title,
                subtitle: nil,
                posterUrl: row.artworkURL?.absoluteString
            ),
            expectedScope: expectedScope
        )
        // A start that finished after an account or profile switch is closed
        // only if the player still owns this exact start's session generation;
        // a plain CarPlay disconnect leaves the driver's book playing.
        guard AccountScope.current == expectedScope else {
            if case .playing(let startedGeneration) = outcome,
               player.activeSessionGeneration == startedGeneration {
                await store.close()
            }
            return
        }
        // A slow start must not replace a screen opened while it was loading.
        guard interfaceController.topTemplate === detail,
              isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        switch outcome {
        case .playing:
            nowPlaying.show()
        case .failed(let error):
            CarPlayTemplates.showAlert(CarPlayTemplates.playbackFailureMessage(error), on: interfaceController)
        case .superseded:
            break
        }
    }

    // MARK: - Observation

    private struct PlayerSnapshot: Equatable {
        let contentId: String?
        let isPlaying: Bool
    }

    private func observePlayer() {
        playerObservation = CarPlayObservation { [weak self] in
            PlayerSnapshot(contentId: self?.player.context?.contentId, isPlaying: self?.player.isPlaying ?? false)
        } onChange: { [weak self] snapshot in
            self?.playerDidChange(snapshot)
        }
    }

    private func playerDidChange(_ snapshot: PlayerSnapshot) {
        guard isConnected else { return }
        for item in bookItems.allObjects {
            item.isPlaying = snapshot.isPlaying && (item.userInfo as? CarPlayBookRow)?.isPlaying(player.context) == true
        }
        // Listening in the car is using the profile, so it holds off the
        // profile's away timeout while the session is authenticated and not
        // already expired.
        if snapshot.isPlaying,
           shownState == .authenticated,
           AuthService.shared.profileId != nil {
            ProfileLaunchPreferences.shared.holdAwayInterval()
        }
    }

    /// Rebuilds the screens when the account, profile or server changes,
    /// from whatever scene or task changed it. The active identity lives in
    /// shared defaults, so every defaults write is a chance it changed.
    private func observeIdentity() {
        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.identityMayHaveChanged() }
        })
        notificationObservers.append(center.addObserver(
            forName: .siloSessionExpired, object: nil, queue: .main
        ) { [weak self] notification in
            guard let event = notification.object as? SessionExpiryEvent,
                  event.disposition == .persistentSessionCleared else { return }
            MainActor.assumeIsolated { self?.sessionExpired(event) }
        })
        notificationObservers.append(center.addObserver(
            forName: .siloProfileSelectionRequired, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.profileSelectionRequired() }
        })
        // The server stopped accepting the profile (a PIN was added, access
        // changed). The phone recovers from this, but it may have no window;
        // recovery is safe to start from several observers.
        notificationObservers.append(center.addObserver(
            forName: .siloProfileVerificationRequired, object: nil, queue: .main
        ) { notification in
            guard let event = notification.object as? ProfileVerificationRequiredEvent else { return }
            Task { await AuthService.shared.recoverFromProfileVerificationRequired(event) }
        })
    }

    /// Rebuilds once the identity writes settle, when the account, profile
    /// or server changed, or while a message is shown (a sign-in can keep
    /// the same account and profile).
    private func identityMayHaveChanged() {
        guard isConnected else { return }
        let scopeChanged = AccountScope.current != builtIdentity
        if scopeChanged {
            scopeGeneration += 1
            librariesTask?.cancel()
            librariesTask = nil
        }
        if !scopeChanged, shownState == .needsProfile, builtIdentity != nil { return }
        guard scopeChanged || shownState != .authenticated else { return }
        rebuild(after: .milliseconds(400))
    }

    /// The server refused the session: the phone closes the player for it,
    /// and so does the car, which may be the only scene.
    private func sessionExpired(_ event: SessionExpiryEvent) {
        Task { [weak self] in
            guard await TokenStore.shared.shouldConsumeSessionExpiryEvent(event) else { return }
            self?.scopeGeneration += 1
            await self?.store.close()
            self?.rebuild(after: .zero)
        }
    }

    /// The profile that owned the player is gone.
    private func profileSelectionRequired() {
        Task { [weak self] in
            if AuthService.shared.profileId == nil {
                self?.scopeGeneration += 1
                await self?.store.close()
            }
            self?.rebuild(after: .zero)
        }
    }

    /// Leaving the car with nothing playing and the phone app not in use
    /// starts the profile's away interval, as backgrounding the phone does.
    /// Never overwrites an already-expired away interval.
    private func startAwayIntervalIfUnused() {
        guard AuthService.shared.profileId != nil,
              !player.isPlaying,
              !ProfileLaunchPreferences.isAppOnScreen else { return }
        ProfileLaunchPreferences.shared.markBackgrounded(at: .now)
    }
}

// MARK: - Template callbacks

extension CarPlayController: CPTabBarTemplateDelegate {
    nonisolated func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        MainActor.assumeIsolated {
            guard isConnected, shownState == .authenticated else { return }
            if selectedTemplate === downloadsTemplate {
                reloadDownloads()
            } else if !librariesLoaded, selectedTemplate === home?.template || selectedTemplate === libraryTab?.template {
                // Offline at connect: try again now the driver looks.
                retryLibraries()
            } else if let home, selectedTemplate === home.template,
                      Date.now.timeIntervalSince(home.loadedAt ?? .distantPast) > Self.homeRefreshInterval {
                home.load(currentLibrary)
            }
        }
    }
}

/// CarPlay can release the row spinner before playback finishes. Keep the
/// selected book marked until its start ends or another selection replaces it.
@MainActor
final class CarPlayBookLoading {
    enum Selection {
        case list(CPListItem)
        case cover(CPListImageRowItem, Int)
    }

    private var restore: CompletionOnce?

    func clear() {
        restore?()
        restore = nil
    }

    func begin(_ selection: Selection) -> () -> Void {
        clear()
        let message = AppLanguage.string(.commonLoading)
        let reset: CompletionOnce
        switch selection {
        case .list(let item):
            let detail = item.detailText
            item.setDetailText(message)
            reset = CompletionOnce { [weak item] in item?.setDetailText(detail) }
        case .cover(let item, let index):
            guard #available(iOS 26.0, *),
                  item.elements.indices.contains(index) else { return {} }
            let elements = item.elements
            guard let element = elements[index] as? CPListImageRowItemRowElement else { return {} }
            let subtitle = element.subtitle
            element.subtitle = message
            item.elements = elements
            reset = CompletionOnce { [weak item] in
                guard let item else { return }
                element.subtitle = subtitle
                let elements = item.elements
                item.elements = elements
            }
        }
        // Once cleared, an older start cannot undo a second tap on the same book.
        restore = reset
        return { reset() }
    }
}

/// Runs a row callback once even when multiple tasks can finish it.
@MainActor
private final class CompletionOnce {
    private var completion: (() -> Void)?

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func callAsFunction() {
        completion?()
        completion = nil
    }
}

/// Re-reads `value` whenever an observed property it touched changes, and
/// reports each new value once.
@MainActor
final class CarPlayObservation<Value: Equatable> {
    private let value: () -> Value
    private let onChange: (Value) -> Void
    private var last: Value?
    private var isActive = true

    init(_ value: @escaping () -> Value, onChange: @escaping (Value) -> Void) {
        self.value = value
        self.onChange = onChange
        track()
    }

    func cancel() {
        isActive = false
    }

    private func track() {
        guard isActive else { return }
        let current = withObservationTracking {
            value()
        } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
        if current != last {
            last = current
            onChange(current)
        }
    }
}
#endif
