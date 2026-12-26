#if !os(tvOS)
import SwiftUI

/// Unified General settings screen for iOS, iPadOS, and macOS:
/// Startup (Profile selection), Languages (App language, localization-gated
/// Metadata language), and Features (Audiobooks & Watch Party, default On).
struct GeneralSettingsView: View {
    var viewModel: SettingsViewModel? = nil

    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var appLanguage = AppLanguagePreferences.shared
    @State private var navPrefs = AppNavPreferences.shared
    @State private var experimental = ExperimentalFeatures.shared
    @State private var fallbackViewModel = SettingsViewModel()
    @State private var showLeaveWatchPartyAlert = false

    private var activeViewModel: SettingsViewModel {
        viewModel ?? fallbackViewModel
    }

    private var isAuthenticated: Bool {
        router.authState == .authenticated && AccountScope.current?.profileId != nil
    }

    var body: some View {
        let _ = locale
        TheatreGlassScrollPage {
            startupSection

            if showsLanguagesSection {
                languagesSection
            }

            if activeViewModel.prefs.hasHeldChanges {
                TheatreGlassHeldChangesCard(
                    retry: { await activeViewModel.prefs.retryHeldChanges() },
                    discard: { await activeViewModel.prefs.discardHeldChanges() }
                )
            }

            if isAuthenticated {
                featuresSection
            }

            if isAuthenticated, activeViewModel.offersNotInterested {
                TheatreGlassSection {
                    TheatreGlassNavigationRow(
                        title: .settingsNotInterestedTitle,
                        subtitle: .settingsNotInterestedSummary
                    ) {
                        NotInterestedSettingsView()
                    }
                }
            }
        }
        .settingsPage(title: .settingsCategoryGeneral)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .onAppear(perform: navPrefs.refresh)
        .task {
            if isAuthenticated { await activeViewModel.loadNotInterestedOffer() }
        }
        .task {
            async let language: Void = appLanguage.refresh()
            if viewModel == nil, isAuthenticated {
                async let settings: Void = fallbackViewModel.loadSettings()
                _ = await (language, settings)
            } else {
                await language
            }
        }
        .alert(
            Text(.watchPartyOptionsLeave),
            isPresented: $showLeaveWatchPartyAlert
        ) {
            Button(.watchPartyOptionsLeave, role: .destructive) {
                WatchPartyEntry.setEnabled(false)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(WatchPartyEntry.turnOffMessage)
        }
        .onChange(of: WatchPartySession.shared.isEngaged) { _, engaged in
            // The party ended while the question was open.
            if !engaged { showLeaveWatchPartyAlert = false }
        }
    }

    // MARK: - Startup

    private var startupSection: some View {
        TheatreGlassSection(
            title: .settingsSectionStartup,
            footer: launchPreferences.behavior.standardDescription
        ) {
            TheatreGlassPickerRow(
                title: .settingsControlProfileSelection,
                value: launchPreferences.behavior.title,
                options: ProfileLaunchBehavior.allCases.map {
                    SettingsChoice(id: $0.rawValue, label: $0.title)
                },
                selection: Binding(
                    get: { launchPreferences.behavior.rawValue },
                    set: { raw in
                        if let behavior = ProfileLaunchBehavior(rawValue: raw) {
                            launchPreferences.behavior = behavior
                        }
                    }
                )
            )
        }
    }

    // MARK: - Languages

    private var showsAppLanguage: Bool {
        appLanguage.currentChoice != nil
    }

    /// Metadata language is gated on localization availability (canonical
    /// settings contract support), NOT AI-only.
    private var showsMetadataLanguage: Bool {
        isAuthenticated && !activeViewModel.prefs.serverUpgradeRequired
    }

    private var showsLanguagesSection: Bool {
        showsAppLanguage || showsMetadataLanguage
    }

    private var languagesSection: some View {
        TheatreGlassSection(
            title: .settingsSectionLanguages,
            footer: languagesFooter
        ) {
            if showsAppLanguage {
                TheatreGlassPickerRow(
                    title: .settingsControlAppLanguage,
                    subtitle: .settingsGeneralAppLanguageFooter,
                    value: appLanguage.selectedLabel,
                    options: appLanguage.options.map {
                        SettingsChoice(id: $0.id, label: $0.label)
                    },
                    selection: Binding(
                        get: { appLanguage.currentChoice?.tag ?? "" },
                        set: { id in Task { await appLanguage.select(id.isEmpty ? nil : id) } }
                    )
                )
                .disabled(appLanguage.isBusy)
                if let message = appLanguage.errorMessage { languageError(message) }
            }

            if showsAppLanguage && showsMetadataLanguage {
                TheatreGlassDivider()
            }

            if showsMetadataLanguage {
                TheatreGlassPickerRow(
                    title: .settingsControlMetadataLanguage,
                    subtitle: .settingsGeneralMetadataLanguageFooter,
                    value: metadataLanguageValue,
                    options: metadataLanguageChoices,
                    selection: Binding(
                        get: { activeViewModel.prefs.preferredMetadataLanguage },
                        set: { value in
                            Task { await activeViewModel.prefs.setPreferredMetadataLanguage(value) }
                        }
                    )
                )
                if let message = activeViewModel.prefs.metadataError { languageError(message) }
            }
        }
    }

    private func languageError(_ message: LocalizedStringResource) -> some View {
        Text(message)
            .font(.subheadline)
            .foregroundStyle(Color.siloError)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.bottom, 12)
    }

    private var languagesFooter: LocalizedStringResource? {
        if let stored = appLanguage.currentChoice?.tag,
           AppLanguage.match(stored, shipped: appLanguage.shipped) == nil {
            return .settingsAppLanguageUnshippedFooter(AppLanguage.endonym(stored))
        }
        return nil
    }

    private var metadataLanguageChoices: [SettingsChoice] {
        let unsetLabel = SettingPresentationMetadata.unsetLabel(
            for: .catalogMetadataLanguage,
            fallback: "Library default",
            language: AppLanguage.language(of: locale)
        )
        return [SettingsChoice(id: PlaybackPrefSentinel.none, label: .verbatim(unsetLabel))]
            + activeViewModel.metadataLanguageOptions.map {
                SettingsChoice(id: $0.code, label: .verbatim($0.label))
            }
    }

    private var metadataLanguageValue: LocalizedStringResource {
        let current = activeViewModel.prefs.preferredMetadataLanguage
        return metadataLanguageChoices.first(where: { $0.id == current })?.label
            ?? .verbatim(PlaybackLanguageOption.label(forCode: current))
    }

    // MARK: - Features

    private var featuresSection: some View {
        TheatreGlassSection(title: .settingsSectionFeatures) {
            TheatreGlassToggleRow(
                title: .settingsGeneralAudiobooksTitle,
                subtitle: .settingsGeneralAudiobooksSubtitle,
                isOn: Binding(
                    get: { navPrefs.showAudiobooks },
                    set: { navPrefs.setShowAudiobooks($0) }
                )
            )

            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .settingsGeneralWatchPartyTitle,
                subtitle: .settingsGeneralWatchPartySubtitle,
                isOn: Binding(
                    get: { experimental.isEnabled(.watchParty) },
                    set: { enabled in
                        if !enabled && WatchPartySession.shared.isEngaged {
                            showLeaveWatchPartyAlert = true
                        } else {
                            WatchPartyEntry.setEnabled(enabled)
                        }
                    }
                )
            )
        }
    }
}
#endif
