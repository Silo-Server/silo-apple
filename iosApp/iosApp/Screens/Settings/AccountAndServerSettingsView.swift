#if !os(tvOS)
import SwiftUI

/// Unified Account & Server screen for iOS, iPadOS, and macOS:
/// Active server card, Servers & accounts, iOS Sign in a TV or device,
/// and server-gated External sign-in.
struct AccountAndServerSettingsView: View {
    let viewModel: SettingsViewModel
    let accountSignIn: AccountSignInModel
    var originScene: AccountAlertScene = .main
    var onSwitchProfile: (() -> Void)? = nil

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    #if os(iOS)
    @State private var showsSignInTV = false
    #endif

    var body: some View {
        let _ = locale
        TheatreGlassScrollPage {
            activeServerCard
            managementSection
        }
        .settingsPage(title: .settingsCategoryAccountServer)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .task { await accountSignIn.load() }
        #if os(iOS)
        .sheet(isPresented: $showsSignInTV) {
            SignInTVView(onAddAccount: { server, link, choosingAccount in
                showsSignInTV = false
                router.addAccount(forTVApproval: link, on: server, choosingAccount: choosingAccount)
            }, onClose: { showsSignInTV = false })
        }
        #endif
    }

    private var activeServerCard: some View {
        TheatreGlassSection {
            HStack(spacing: 13) {
                ProfileAvatarView(
                    avatar: viewModel.activeProfile?.avatarEmoji,
                    imageUrl: viewModel.activeProfile?.avatarImageUrl,
                    name: viewModel.displayName,
                    size: 46
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(viewModel.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                            .fixedSize(horizontal: false, vertical: true)

                        if viewModel.userInfo?.isAdmin == true {
                            Text(.settingsAccountAdmin)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.siloSettingsTextSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.085), in: Capsule())
                        }
                    }

                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.siloSwitchOn)
                            .frame(width: 7, height: 7)
                            .shadow(color: Color.siloSwitchOn.opacity(0.55), radius: 4)
                            .accessibilityHidden(true)

                        Text(verbatim: viewModel.serverDisplayName)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !viewModel.serverUrl.isEmpty, viewModel.serverDisplayName != viewModel.serverUrl {
                        Text(verbatim: viewModel.serverUrl)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSettingsTextTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    if let onSwitchProfile {
                        onSwitchProfile()
                    } else {
                        router.switchProfile()
                    }
                } label: {
                    Text(.menuSwitchProfile)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.siloSettingsTextPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
        }
    }

    private var managementSection: some View {
        TheatreGlassSection {
            TheatreGlassNavigationRow(
                title: .accountsTitle,
                systemImage: "person.2.fill",
                value: .verbatim(viewModel.serverDisplayName)
            ) {
                AccountsSettingsView(originScene: originScene)
            }

            #if os(iOS)
            TheatreGlassDivider()

            TheatreGlassActionRow(
                title: .signInTvSettingsLabel,
                systemImage: "tv",
                showsChevron: true
            ) {
                showsSignInTV = true
            }
            #endif

            if accountSignIn.showsEntry {
                TheatreGlassDivider()

                TheatreGlassNavigationRow(
                    title: .settingsSignInTitle,
                    systemImage: "person.badge.key.fill",
                    value: accountSignIn.identities.first.map { .verbatim($0.providerName) }
                ) {
                    AccountSignInView(model: accountSignIn)
                }
                .accessibilityIdentifier("settings.accountSignIn")
            }
        }
    }
}
#endif
