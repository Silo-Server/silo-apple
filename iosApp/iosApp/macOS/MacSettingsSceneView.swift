#if os(macOS)
import AppKit
import SwiftUI

/// Native macOS Settings window (`⌘,`) in Silo's Theatre Glass 2-pane split
/// layout. Shares the live `AppRouter` from `SiloApp` so account/profile
/// actions act directly on the main app window while leaving the user's
/// current catalog screen intact.
///
/// Session-bound categories (Appearance, Playback, Subtitles, Downloads,
/// Account & Server) are gated on authentication and keyed by server, account,
/// and profile so switching profiles or signing out never leaves stale state
/// on screen.
struct MacSettingsSceneView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.openWindow) private var openWindow
    @State private var scene = AccountAlertScene.settings(UUID())
    @State private var registry = ServerRegistry.shared
    @State private var viewModel = SettingsViewModel()
    @State private var accountSignIn = AccountSignInModel.live()
    @State private var downloadManager = DownloadManager.shared
    @State private var selectedCategory: AppleSettingsCategory = .general

    private struct SessionKey: Equatable, Hashable {
        let isAuthenticated: Bool
        let generation: UInt64
        let switching: Bool
        let serverId: String?
        let localAccountId: String?
        let profileId: String?
    }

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

    private var visibleCategories: [AppleSettingsCategory] {
        AppleSettingsCategory.allCases.filter { category in
            if category.requiresSession && !isAuthenticated {
                return false
            }
            if category == .downloads {
                return downloadManager.showsDownloads
            }
            if category == .gettingStarted {
                return OnboardingFinishSetupStore.shared.isAvailable
            }
            return true
        }
    }

    var body: some View {
        let _ = locale
        HStack(spacing: 0) {
            sidebarRail
                .frame(width: 232)

            Rectangle()
                .fill(Color.siloSettingsDivider)
                .frame(width: 1)

            NavigationStack {
                detailView(for: selectedCategory)
            }
            .id("\(selectedCategory.rawValue)-\(sessionKey.hashValue)")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { SettingsBackdrop() }
        .preferredColorScheme(.dark)
        .frame(minWidth: 780, idealWidth: 860, minHeight: 560, idealHeight: 620)
        .modifier(ConfigurationVisibility(authenticated: isAuthenticated))
        .modifier(AccountRemovalConfirmationModifier(router: router, scene: scene))
        .onAppear { router.settingsScene = scene }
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
            if !available && selectedCategory == .downloads {
                selectedCategory = .general
            }
        }
        .onChange(of: OnboardingFinishSetupStore.shared.isAvailable) { _, available in
            if !available && selectedCategory == .gettingStarted {
                selectedCategory = .general
            }
        }
        .onChange(of: isAuthenticated) { wasAuthenticated, nowAuthenticated in
            if !nowAuthenticated, selectedCategory.requiresSession {
                selectedCategory = .general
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

    // MARK: - Left Category Rail

    private var sidebarRail: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isAuthenticated {
                profileHeader
            } else {
                Text(.settingsTitle)
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(visibleCategories) { category in
                        railButton(for: category)
                    }
                }
                .padding(.vertical, 2)
            }

            Spacer(minLength: 4)

            if isAuthenticated {
                Button(role: .destructive) {
                    router.signOutAndReset(originScene: scene)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(.settingsSignOut)
                            .font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Color.siloSettingsDanger)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color.siloSettingsDanger.opacity(0.085), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.siloSettingsDanger.opacity(0.18), lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color.black.opacity(0.28))
    }

    private var profileHeader: some View {
        Button {
            switchProfile()
        } label: {
            HStack(spacing: 10) {
                ProfileAvatarView(
                    avatar: viewModel.activeProfile?.avatarEmoji,
                    imageUrl: viewModel.activeProfile?.avatarImageUrl,
                    name: viewModel.displayName,
                    size: 34
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(viewModel.displayName)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .lineLimit(1)
                    Text(verbatim: viewModel.serverDisplayName)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.siloSettingsTextTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background(Color.siloSettingsGlass, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(.menuSwitchProfile))
    }

    private func railButton(for category: AppleSettingsCategory) -> some View {
        let isSelected = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            HStack(spacing: 10) {
                TheatreGlassIconChip(
                    systemImage: category.systemImage,
                    isHighlighted: isSelected,
                    size: 25
                )
                Text(category.title)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Color.white : Color.siloSettingsTextPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.11))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Detail Routing

    @ViewBuilder
    private func detailView(for category: AppleSettingsCategory) -> some View {
        switch category {
        case .gettingStarted:
            GettingStartedSettingsView(onOpenPlayback: { selectedCategory = .playback }, onOpenForYou: {
                router.popToRoot()
                router.switchTab(to: .recommendations)
                bringMainWindowForward()
            }, onOpenIntroduction: bringMainWindowForward)
        case .general:
            GeneralSettingsView(viewModel: viewModel)
        case .appearance:
            InterfaceCustomizationView()
        case .playback:
            PlaybackSettingsView(viewModel: viewModel)
        case .subtitles:
            SubtitleSettingsView(viewModel: viewModel)
        case .downloads:
            DownloadStoreGate(onBack: { selectedCategory = .general }) {
                DownloadsSettingsView()
            }
        case .accountServer:
            AccountAndServerSettingsView(
                viewModel: viewModel,
                accountSignIn: accountSignIn,
                originScene: scene,
                onSwitchProfile: switchProfile
            )
        case .supportAbout:
            SupportAndAboutSettingsView()
        }
    }

    private func switchProfile() {
        router.switchProfile()
        bringMainWindowForward()
    }

    private func bringMainWindowForward() {
        openWindow(id: SiloApp.macMainWindowID)
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif
