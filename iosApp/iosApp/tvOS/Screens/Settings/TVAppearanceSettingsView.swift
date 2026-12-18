#if os(tvOS)
import SwiftUI

/// Unified tvOS Appearance settings pane split cleanly from General:
/// Home (Home screen & library row customization), Cards (Poster size inline
/// pills), and Title pages (Show title art, Theme music single Off|Once|Loop,
/// Show advisory age, and episode spoilers moved from Playback).
struct TVAppearanceSettingsPane: View {
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding

    @State private var preferences = UICustomizationPreferences.shared
    @State private var titleArt = TitleArtPreferences.shared
    @State private var themeMusic = ThemeMusicPreferences.shared
    @State private var spoilers = EpisodeSpoilerPreferences.shared
    @StateObject private var advisoryAgePreference = AdvisoryAgePreferenceStore.shared
    @State private var customizingPage: TVCustomizablePage?
    @State private var customizableLibraries: [Library] = []
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            homeSection
            cardsSection
            if showsTitlePagesSection {
                titlePagesSection
            }
        }
        .fullScreenCover(item: $customizingPage) { page in
            TVHomeSectionsSettingsSheet(scope: page.scope, pageName: page.name) {
                customizingPage = nil
            }
        }
        .task {
            do {
                let response = try await StartupContentPrefetcher.fetchUserLibraries()
                try Task.checkCancellation()
                customizableLibraries = response.libraries
            } catch is CancellationError {
                // A newer library notification may already have populated this list.
            } catch {
                if !Task.isCancelled { customizableLibraries = [] }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .userLibrariesDidRefresh)) { note in
            if let response = (note.object as? StartupContentPrefetcher.LibraryUpdate)?.current {
                customizableLibraries = response.libraries
            }
        }
        .task {
            async let preferencesRefresh: Void = preferences.refresh()
            async let titleArtRefresh: Void = titleArt.refresh()
            async let advisoryRefresh: Void = advisoryAgePreference.refresh()
            async let themeMusicRefresh: Void = themeMusic.refresh()
            async let spoilersRefresh: Void = spoilers.refresh()
            _ = await (preferencesRefresh, titleArtRefresh, advisoryRefresh, themeMusicRefresh, spoilersRefresh)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task {
                async let preferencesRefresh: Void = preferences.refresh()
                async let titleArtRefresh: Void = titleArt.refresh()
                async let themeMusicRefresh: Void = themeMusic.refresh()
                async let spoilersRefresh: Void = spoilers.refresh()
                _ = await (preferencesRefresh, titleArtRefresh, themeMusicRefresh, spoilersRefresh)
            }
        }
    }

    // MARK: - Home

    @ViewBuilder
    private var homeSection: some View {
        TVSettingsSectionHeader(.settingsSectionHome)

        TVSettingsPickerRow(
            title: .settingsAppearanceHomeScreen,
            value: .settingsAppearanceCustomizeRows
        ) {
            customizingPage = TVCustomizablePage(scope: .home, name: nil)
        }
        .focused(detailFocus, equals: .appearanceHome)

        ForEach(customizableLibraries) { library in
            TVSettingsPickerRow(
                title: .verbatim(library.name),
                value: .settingsAppearanceCustomizeRows
            ) {
                customizingPage = TVCustomizablePage(scope: .library(library.id), name: library.name)
            }
            .focused(detailFocus, equals: .appearanceLibrary(library.id))
        }
    }

    // MARK: - Cards

    @ViewBuilder
    private var cardsSection: some View {
        TVSettingsSectionHeader(.settingsSectionCards)

        TVSettingsSegmentedCycleRow(
            title: .settingsCardsPosterSize,
            options: CardPosterSize.allCases.map {
                TVSegmentedOption(id: $0, label: $0.title)
            },
            selection: preferences.cardPresentation.posterSize
        ) { nextSize in
            preferences.setPosterSize(nextSize)
        }
        .focused(detailFocus, equals: .appearancePosterSize)
        .disabled(!preferences.allowsEditing)

        if let message = preferences.capabilityMessage {
            TVSettingsFooter(.verbatim(message))
        } else if let message = preferences.syncErrorMessage,
                  message != HeldSettingChange.message {
            TVSettingsWarningFooter(.verbatim(message))
        }

        if preferences.hasHeldChanges {
            TVHeldSettingChangesRows(
                retry: { preferences.retryHeldChanges() },
                discard: { await preferences.discardHeldChanges() }
            )
        }
    }

    // MARK: - Title pages

    private var showsTitlePagesSection: Bool {
        titleArt.isOffered || themeMusic.isOffered || advisoryAgePreference.isSupported || spoilers.showsSettings
    }

    @ViewBuilder
    private var titlePagesSection: some View {
        TVSettingsSectionHeader(.settingsSectionTitlePages)

        if titleArt.isOffered {
            TVSettingsToggleRow(
                title: .settingsControlTitleArt,
                isOn: titleArt.showsTitleArt
            ) {
                titleArt.setShowTitleArt(!titleArt.showsTitleArt)
            }
            .focused(detailFocus, equals: .appearanceTitleArt)
            .disabled(!titleArt.allowsEditing)

            TVSettingsToggleRow(
                title: .settingsInterfaceApplyToAllDevices,
                isOn: titleArt.appliesToAllDevices
            ) {
                titleArt.setAppliesToAllDevices(!titleArt.appliesToAllDevices)
            }
            .focused(detailFocus, equals: .appearanceTitleArtScope)
            .disabled(!titleArt.allowsEditing)

            if let message = titleArt.errorMessage ?? titleArt.readErrorMessage {
                TVSettingsWarningFooter(.verbatim(message))
            }
        }

        if themeMusic.isOffered {
            TVSettingsSegmentedCycleRow(
                title: .settingsThemeMusicTitle,
                options: ThemeMusicMode.allCases.map {
                    TVSegmentedOption(id: $0, label: $0.label)
                },
                selection: themeMusic.mode
            ) { nextMode in
                themeMusic.setMode(nextMode)
            }
            .focused(detailFocus, equals: .appearanceThemeMusic)
            .disabled(!themeMusic.allowsEditing)

            if let message = themeMusic.errorMessage {
                TVSettingsWarningFooter(.verbatim(message))
            }
        }

        if advisoryAgePreference.isSupported {
            TVSettingsToggleRow(
                title: .settingsGeneralShowAdvisoryAge,
                isOn: advisoryAgePreference.showsAdvisoryAge
            ) {
                Task {
                    await advisoryAgePreference.setShowsAdvisoryAge(!advisoryAgePreference.showsAdvisoryAge)
                }
            }
            .focused(detailFocus, equals: .appearanceAdvisoryAge)
            .disabled(!advisoryAgePreference.canEdit)

            if let writeError = advisoryAgePreference.writeError {
                TVSettingsWarningFooter(.verbatim(writeError))
            }
        }

        if spoilers.showsSettings {
            TVSettingsToggleRow(
                title: .settingsManifestCatalogHideUnwatchedEpisodeImagesLabel,
                isOn: spoilers.settings[.images]
            ) {
                spoilers.set(.images, to: !spoilers.settings[.images])
            }
            .focused(detailFocus, equals: .appearanceBlurThumbnails)
            .disabled(!spoilers.allowsEditing)

            TVSettingsToggleRow(
                title: .settingsManifestCatalogHideUnwatchedEpisodeOverviewsLabel,
                isOn: spoilers.settings[.overviews]
            ) {
                spoilers.set(.overviews, to: !spoilers.settings[.overviews])
            }
            .focused(detailFocus, equals: .appearanceHideDescriptions)
            .disabled(!spoilers.allowsEditing)

            if let status = spoilers.statusMessage {
                TVSettingsFooter(.verbatim(status))
            }
            ForEach(EpisodeSpoilerSetting.allCases, id: \.self) { setting in
                if let error = spoilers.writeErrors[setting.key] {
                    TVSettingsWarningFooter(.verbatim(error))
                }
            }
        }
    }
}
#endif
