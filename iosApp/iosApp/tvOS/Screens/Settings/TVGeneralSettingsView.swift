#if os(tvOS)
import SwiftUI

/// Unified tvOS General settings pane: Startup (Profile selection, Apple TV
/// user pairing), Languages (App language, localization-gated Metadata
/// language), and Features (Audiobooks & Watch Party, default On).
///
/// Every control is a single native focus target so Left returns cleanly to
/// the selected category in the rail (`docs/tvos-focus.md`). Everyday row
/// captions live in the fixed 1-line bottom contextual caption bar.
struct TVGeneralSettingsPane: View {
    let viewModel: SettingsViewModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPicker: (TVSettingsPickerRequest) -> Void
    let changePairedProfile: () -> Void
    let onRequestDisableWatchParty: () -> Void

    @State private var appLanguage = AppLanguagePreferences.shared
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var navPrefs = AppNavPreferences.shared
    @State private var experimental = ExperimentalFeatures.shared
    @State private var registry = ServerRegistry.shared
    @State private var gettingStarted = OnboardingFinishSetupStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            startupSection

            if showsAppLanguage || showsMetadataLanguage {
                languagesSection
            }

            if viewModel.prefs.hasHeldChanges {
                TVHeldSettingChangesRows(
                    retry: { await viewModel.prefs.retryHeldChanges() },
                    discard: { await viewModel.prefs.discardHeldChanges() }
                )
            }

            featuresSection

            if gettingStarted.isAvailable {
                gettingStartedSection
            }
        }
        .task {
            navPrefs.refresh()
            await appLanguage.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await appLanguage.refresh() }
        }
    }

    // MARK: - Startup

    @ViewBuilder
    private var startupSection: some View {
        TVSettingsSectionHeader(.settingsSectionStartup)

        TVSettingsPickerRow(
            title: .settingsControlProfileSelection,
            value: launchPreferences.behavior.title
        ) {
            presentPicker(TVSettingsPickerRequest(
                title: .settingsControlProfileSelection,
                options: TVSettingsOptions.profileLaunch,
                selection: $launchPreferences.behaviorID,
                returnFocus: .generalProfileLaunch
            ))
        }
        .focused(detailFocus, equals: .generalProfileLaunch)

        TVSettingsPickerRow(
            title: .settingsGeneralPairedProfile,
            value: pairedProfileName,
            action: changePairedProfile
        )
        .focused(detailFocus, equals: .generalAppleTVUser)
    }

    // MARK: - Languages

    private var showsAppLanguage: Bool {
        appLanguage.currentChoice != nil
    }

    /// Metadata language is gated on localization availability (canonical
    /// settings contract support), NOT AI-only.
    private var showsMetadataLanguage: Bool {
        !viewModel.prefs.serverUpgradeRequired
    }

    @ViewBuilder
    private var languagesSection: some View {
        TVSettingsSectionHeader(.settingsSectionLanguages)

        if showsAppLanguage {
            TVSettingsPickerRow(
                title: .settingsControlAppLanguage,
                value: appLanguage.selectedLabel
            ) {
                guard !appLanguage.isBusy else { return }
                presentPicker(TVSettingsPickerRequest(
                    title: .settingsControlAppLanguage,
                    options: appLanguage.options.map { TVSettingsOption(id: $0.id, label: $0.label) },
                    selection: Binding(
                        get: { appLanguage.currentChoice?.tag ?? "" },
                        set: { id in Task { await appLanguage.select(id.isEmpty ? nil : id) } }
                    ),
                    returnFocus: .generalAppLanguage
                ))
            }
            .focused(detailFocus, equals: .generalAppLanguage)
            .disabled(appLanguage.isBusy)

            if let message = appLanguage.errorMessage {
                TVSettingsWarningFooter(message)
            }
        }

        if showsMetadataLanguage {
            let options = TVSettingsOptions.metadataLanguage(
                viewModel.metadataLanguageOptions,
                language: AppLanguage.language(of: locale)
            )
            TVSettingsPickerRow(
                title: .settingsControlMetadataLanguage,
                value: TVSettingsOptions.label(for: viewModel.prefs.preferredMetadataLanguage, in: options)
            ) {
                presentPicker(TVSettingsPickerRequest(
                    title: .settingsControlMetadataLanguage,
                    options: options,
                    selection: Binding(
                        get: { viewModel.prefs.preferredMetadataLanguage },
                        set: { value in Task { await viewModel.prefs.setPreferredMetadataLanguage(value) } }
                    ),
                    returnFocus: .generalMetadataLanguage
                ))
            }
            .focused(detailFocus, equals: .generalMetadataLanguage)
            if let message = viewModel.prefs.metadataError {
                TVSettingsWarningFooter(message)
            }
        }
    }

    // MARK: - Features

    @ViewBuilder
    private var featuresSection: some View {
        TVSettingsSectionHeader(.settingsSectionFeatures)

        TVSettingsToggleRow(
            title: .settingsGeneralAudiobooksTitle,
            isOn: navPrefs.showAudiobooks
        ) {
            navPrefs.setShowAudiobooks(!navPrefs.showAudiobooks)
        }
        .focused(detailFocus, equals: .generalAudiobooks)

        TVSettingsToggleRow(
            title: .settingsGeneralWatchPartyTitle,
            isOn: experimental.isEnabled(.watchParty)
        ) {
            let turningOff = experimental.isEnabled(.watchParty)
            if turningOff && WatchPartySession.shared.isEngaged {
                onRequestDisableWatchParty()
            } else {
                ExperimentalFeature.watchParty.setEnabled(!turningOff)
            }
        }
        .focused(detailFocus, equals: .generalWatchParty)
    }

    // MARK: - Getting Started

    /// The TV welcome again, with what to finish on a phone.
    @ViewBuilder
    private var gettingStartedSection: some View {
        TVSettingsSectionHeader(.settingsSectionGettingStarted)

        TVSettingsPickerRow(title: .settingsGettingStartedReplay, value: .verbatim("")) {
            gettingStarted.openIntroduction()
        }
        .focused(detailFocus, equals: .generalGettingStarted)
    }

    private var pairedProfileName: LocalizedStringResource {
        guard registry.activeServerId != nil,
              let remembered = launchPreferences.rememberedProfile(
                  forAccount: AccountScope.current?.localAccountId
              ) else {
            return .settingsGeneralNotPaired
        }
        guard let activeProfile = viewModel.activeProfile,
              activeProfile.id == remembered.profileID else {
            return .settingsGeneralSavedProfile
        }
        return .verbatim(activeProfile.name)
    }
}
#endif

/// A page whose rows can be customized from Apple TV Settings.
struct TVCustomizablePage: Identifiable, Hashable {
    let scope: ProfileSectionsScope
    /// The library's name; nil for Home.
    let name: String?

    var id: ProfileSectionsScope { scope }
}
