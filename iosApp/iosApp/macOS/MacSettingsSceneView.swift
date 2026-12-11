#if os(macOS)
import SwiftUI

/// Native macOS Settings window (`⌘,`). Shares the live `AppRouter` from
/// `SiloApp` so account/profile actions act directly on the main app window
/// while leaving the user's current catalog screen intact.
struct MacSettingsSceneView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @State private var viewModel = SettingsViewModel()
    @State private var accountSignIn = AccountSignInModel.live()
    @State private var downloadManager = DownloadManager.shared

    private enum Pane: Hashable {
        case general
        case interface
        case playback
        case subtitles
        case downloads
        case accounts
        case about
    }

    @State private var selectedPane: Pane = .general

    var body: some View {
        let _ = locale
        TabView(selection: $selectedPane) {
            Tab(value: Pane.general) {
                NavigationStack {
                    GeneralSettingsView()
                }
            } label: {
                Label(.settingsGeneral, systemImage: "gearshape")
            }

            Tab(value: Pane.interface) {
                NavigationStack {
                    InterfaceCustomizationView()
                }
            } label: {
                Label(.settingsInterfaceTitle, systemImage: "rectangle.3.group")
            }

            Tab(value: Pane.playback) {
                NavigationStack {
                    PlaybackSettingsView(viewModel: viewModel)
                }
            } label: {
                Label(.settingsPlayback, systemImage: "play")
            }

            Tab(value: Pane.subtitles) {
                NavigationStack {
                    SubtitleSettingsView(viewModel: viewModel)
                }
            } label: {
                Label(.settingsSubtitles, systemImage: "captions.bubble")
            }

            if downloadManager.downloadsEnabled {
                Tab(value: Pane.downloads) {
                    NavigationStack {
                        DownloadsSettingsView()
                    }
                } label: {
                    Label(.settingsDownloadsTitle, systemImage: "arrow.down.circle")
                }
            }

            Tab(value: Pane.accounts) {
                NavigationStack {
                    accountsPane
                }
            } label: {
                Label(.accountsTitle, systemImage: "person.2")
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
        .task {
            await viewModel.loadSettings()
        }
        .task {
            await accountSignIn.load()
        }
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
                NavigationLink {
                    AccountsSettingsView()
                } label: {
                    LabeledContent(.accountsTitle) {
                        Text(verbatim: viewModel.serverDisplayName)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
            }

            Section {
                Button(.settingsSignOut, role: .destructive) {
                    router.signOutAndReset()
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(Text(.accountsTitle))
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
