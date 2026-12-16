#if os(macOS)
import AppKit
import SwiftUI

/// Native macOS Settings window (`⌘,`). Shares the live `AppRouter` from
/// `SiloApp` so account/profile actions act directly on the main app window
/// while leaving the user's current catalog screen intact.
///
/// Session-bound panes (Interface, Playback, Subtitles, Downloads, Accounts)
/// are gated on authentication and keyed by server, account, and profile so
/// switching profiles or signing out never leaves stale models or actions on
/// screen. Confirmations and errors present in this window when it is active,
/// and handoffs back to setup, sign-in, or profile selection bring the main
/// window forward.
struct MacSettingsSceneView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.openWindow) private var openWindow
    @State private var scene = AccountAlertScene.settings(UUID())
    @State private var registry = ServerRegistry.shared
    @State private var viewModel = SettingsViewModel()
    @State private var accountSignIn = AccountSignInModel.live()
    @State private var downloadManager = DownloadManager.shared
    @State private var syncStore = SyncStore.shared
    @State private var showsSync = false
    @State private var showsSyncRestore = false
    @State private var showsSyncEnroll = false

    private struct SessionKey: Equatable, Hashable {
        let isAuthenticated: Bool
        let generation: UInt64
        let switching: Bool
        let serverId: String?
        let localAccountId: String?
        let profileId: String?
    }

    private enum Pane: Hashable {
        case general
        case interface
        case playback
        case subtitles
        case downloads
        case accounts
        case about

        var requiresSession: Bool {
            switch self {
            case .general, .about: false
            case .interface, .playback, .subtitles, .downloads, .accounts: true
            }
        }
    }

    @State private var selectedPane: Pane = .general

    private var isAuthenticated: Bool {
        router.authState == .authenticated
    }

    private var sessionKey: SessionKey {
        let serverId = registry.activeServerId
        let localAccountId = serverId.flatMap { AccountScope.localAccountId(onServer: $0) }
        return SessionKey(
            isAuthenticated: isAuthenticated,
            generation: SessionConfiguration.shared.generation,
            switching: SessionConfiguration.shared.switchingAccounts,
            serverId: serverId,
            localAccountId: localAccountId,
            profileId: registry.activeProfileId
        )
    }

    var body: some View {
        let _ = locale
        TabView(selection: $selectedPane) {
            Tab(value: Pane.general) {
                NavigationStack {
                    GeneralSettingsView()
                }
                .id(sessionKey)
            } label: {
                Label(.settingsGeneral, systemImage: "gearshape")
            }

            if isAuthenticated {
                Tab(value: Pane.interface) {
                    NavigationStack {
                        InterfaceCustomizationView()
                    }
                    .id(sessionKey)
                } label: {
                    Label(.settingsInterfaceTitle, systemImage: "rectangle.3.group")
                }

                Tab(value: Pane.playback) {
                    NavigationStack {
                        PlaybackSettingsView(viewModel: viewModel)
                    }
                    .id(sessionKey)
                } label: {
                    Label(.settingsPlayback, systemImage: "play")
                }

                Tab(value: Pane.subtitles) {
                    NavigationStack {
                        SubtitleSettingsView(viewModel: viewModel)
                    }
                    .id(sessionKey)
                } label: {
                    Label(.settingsSubtitles, systemImage: "captions.bubble")
                }

                if downloadManager.showsDownloads {
                    Tab(value: Pane.downloads) {
                        NavigationStack {
                            DownloadStoreGate(onBack: { selectedPane = .general }) { DownloadsSettingsView() }
                        }
                        .id(sessionKey)
                    } label: {
                        Label(.settingsDownloadsTitle, systemImage: "arrow.down.circle")
                    }
                }

                Tab(value: Pane.accounts) {
                    NavigationStack {
                        accountsPane
                    }
                    .id(sessionKey)
                } label: {
                    Label(.accountsTitle, systemImage: "person.2")
                }
            }

            Tab(value: Pane.about) {
                NavigationStack {
                    aboutPane
                }
            } label: {
                Label(.settingsAboutTitle, systemImage: "info.circle")
            }
        }
        .frame(width: 680, height: 540)
        .modifier(ConfigurationVisibility(authenticated: isAuthenticated))
        .modifier(AccountRemovalConfirmationModifier(router: router, scene: scene))
        .onAppear {
            router.settingsScene = scene
            try? syncStore.load()
        }
        .task(id: sessionKey) {
            guard isAuthenticated, await HTTPClient.shared.waitForRequestDispatchOpen(), !Task.isCancelled,
                  !SessionConfiguration.shared.switchingAccounts else { return }
            SessionConfiguration.shared.seed()
            guard SessionConfiguration.shared.owner != nil else { return }
            async let config: Void = SessionConfiguration.shared.refresh(reason: "mac_settings")
            async let capability: Void = downloadManager.ensureCapability()
            _ = await (config, capability)
        }
        .onDisappear {
            if router.settingsScene == scene { router.settingsScene = nil }
        }
        .onChange(of: downloadManager.showsDownloads) { _, available in
            if !available && selectedPane == .downloads { selectedPane = .general }
        }
        .onChange(of: isAuthenticated) { wasAuthenticated, nowAuthenticated in
            if !nowAuthenticated, selectedPane.requiresSession {
                selectedPane = .general
            }
            if wasAuthenticated && !nowAuthenticated {
                bringMainWindowForward()
            }
        }
        .onChange(of: router.accountSignIn) { _, request in
            if request != nil {
                bringMainWindowForward()
            }
        }
        .onChange(of: router.profileFlowRevision) { _, _ in
            if router.authState == .needsProfile {
                bringMainWindowForward()
            }
        }
        .task(id: sessionKey) {
            let freshSettings = SettingsViewModel()
            let freshSignIn = AccountSignInModel.live()
            viewModel = freshSettings
            accountSignIn = freshSignIn
            guard sessionKey.isAuthenticated else { return }
            async let settingsLoad: Void = freshSettings.loadSettings()
            async let signInLoad: Void = freshSignIn.load()
            _ = await (settingsLoad, signInLoad)
        }
    }

    private func bringMainWindowForward() {
        openWindow(id: SiloApp.macMainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }

    private var accountsPane: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    ProfileAvatarView(
                        avatar: viewModel.activeProfile?.avatarEmoji,
                        imageUrl: viewModel.activeProfile?.avatarImageUrl,
                        name: viewModel.activeProfile?.name
                            ?? viewModel.userInfo?.username
                            ?? "",
                        size: 48
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.displayName)
                            .font(.headline)
                            .foregroundStyle(Color.siloOnSurface)
                        Text(viewModel.accountSubtitleLine)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                    }

                    Spacer(minLength: 0)

                    Button(.menuSwitchProfile) {
                        router.switchProfile()
                        bringMainWindowForward()
                    }
                }
            } footer: {
                if viewModel.userInfo?.isAdmin == true {
                    Text(.settingsOverviewAdministratorFooter)
                }
            }

            if accountSignIn.showsEntry {
                Section {
                    NavigationLink {
                        AccountSignInView(model: accountSignIn)
                    } label: {
                        LabeledContent(.settingsSignInTitle) {
                            if let provider = accountSignIn.identities.first?.providerName {
                                Text(verbatim: provider)
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                        }
                    }
                }
            }

            Section {
                LabeledContent {
                    Text(syncStatusValue)
                        .foregroundStyle(Color.siloSecondaryText)
                } label: {
                    Label(.siloSyncTitle, systemImage: "lock.icloud")
                }
                if syncStore.enabled {
                    Button(.siloSyncAccounts) { showsSync = true }
                } else {
                    if SyncSettings.canCreate(at: SyncServices.selected.store) {
                        Button(.siloSyncEnable) { showsSyncEnroll = true }
                    }
                    Button(.siloSyncSignIn) { showsSyncRestore = true }
                }
            } header: {
                Text(.siloSyncTitle)
            } footer: {
                Text(.siloSyncIntro)
            }

            Section {
                NavigationLink {
                    AccountsSettingsView(originScene: scene)
                } label: {
                    LabeledContent(.accountsTitle) {
                        Text(verbatim: viewModel.serverDisplayName)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
            }

            Section {
                Button(.settingsSignOut, role: .destructive) {
                    router.signOutAndReset(originScene: scene)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(Text(.accountsTitle))
        .onAppear { try? syncStore.load() }
        .sheet(isPresented: $showsSync, onDismiss: { try? syncStore.load() }) {
            SyncSettings()
        }
        .sheet(isPresented: $showsSyncRestore, onDismiss: { try? syncStore.load() }) {
            SyncRestoreView()
        }
        .sheet(isPresented: $showsSyncEnroll, onDismiss: { try? syncStore.load() }) {
            SyncEnrollmentView(entry: .existingAccounts)
        }
    }

    private var syncStatusValue: LocalizedStringResource {
        if !syncStore.attention.isEmpty { return .siloSyncAttention }
        return syncStore.enabled ? .settingsOn : .settingsOff
    }

    private var aboutPane: some View {
        Form {
            Section(.settingsAboutTitle) {
                LabeledContent(.settingsAboutVersion) {
                    Text(verbatim: SettingsViewModel.versionString)
                        .foregroundStyle(Color.siloSecondaryText)
                }

                Link(destination: SiloLegalLinks.privacyPolicy) {
                    LabeledContent(.settingsAboutPrivacyPolicy) {
                        Image(systemName: "arrow.up.forward")
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }

                NavigationLink {
                    AcknowledgementsView()
                } label: {
                    Text(.settingsAboutAcknowledgements)
                }

                Link(destination: SiloLegalLinks.sourceCode) {
                    LabeledContent(.settingsAboutSourceCode) {
                        Image(systemName: "arrow.up.forward")
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(Text(.settingsAboutTitle))
    }
}
#endif
