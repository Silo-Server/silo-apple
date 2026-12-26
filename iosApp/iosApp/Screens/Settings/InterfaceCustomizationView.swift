#if !os(tvOS)
import SwiftUI

/// Unified Appearance settings screen (renamed from Interface):
/// Home (Home screen › Customize rows), Cards (Poster size inline pills),
/// Title pages (Show title art, Theme music Off|Once|Loop, Advisory age,
/// Blur unwatched thumbnails, Hide unwatched descriptions).
struct InterfaceCustomizationView: View {
    @State private var preferences = UICustomizationPreferences.shared
    @State private var titleArt = TitleArtPreferences.shared
    @State private var themeMusic = ThemeMusicPreferences.shared
    @State private var spoilers = EpisodeSpoilerPreferences.shared
    @StateObject private var advisoryAgePreference = AdvisoryAgePreferenceStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    var body: some View {
        let _ = locale
        TheatreGlassScrollPage {
            homeSection
            cardsSection
            if showsTitlePagesSection {
                titlePagesSection
            }
            if let message = preferences.capabilityMessage {
                TheatreGlassNoticeCard(message: message, systemImage: "server.rack")
            }
            if let message = preferences.syncErrorMessage,
               message != preferences.capabilityMessage,
               message != HeldSettingChange.message {
                TheatreGlassNoticeCard(message: message, systemImage: "icloud.slash")
            }
            if preferences.hasHeldChanges {
                TheatreGlassHeldChangesCard(
                    retry: { await preferences.retryHeldChanges() },
                    discard: { await preferences.discardHeldChanges() }
                )
            }
        }
        .settingsPage(title: .settingsCategoryAppearance)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await refresh() }
        }
    }

    private func refresh() async {
        async let preferencesRefresh: Void = preferences.refresh()
        async let titleArtRefresh: Void = titleArt.refresh()
        async let themeMusicRefresh: Void = themeMusic.refresh()
        async let advisoryRefresh: Void = advisoryAgePreference.refresh()
        async let spoilersRefresh: Void = spoilers.refresh()
        _ = await (preferencesRefresh, titleArtRefresh, themeMusicRefresh, advisoryRefresh, spoilersRefresh)
    }

    // MARK: - Home

    private var homeSection: some View {
        TheatreGlassSection(title: .settingsSectionHome) {
            TheatreGlassNavigationRow(
                title: .settingsAppearanceHomeScreen,
                value: .settingsAppearanceCustomizeRows
            ) {
                IOSHomeSectionsSettingsView()
            }
        }
    }

    // MARK: - Cards

    private var cardsSection: some View {
        TheatreGlassSection(title: .settingsSectionCards) {
            TheatreGlassSegmentedRow(
                title: .settingsCardsPosterSize,
                options: CardPosterSize.allCases.map {
                    TheatreGlassSegmentedOption(id: $0, label: $0.title)
                },
                selection: Binding(
                    get: { preferences.cardPresentation.posterSize },
                    set: { preferences.setPosterSize($0) }
                )
            )
            .disabled(!preferences.allowsEditing)
        }
    }

    // MARK: - Title pages

    private var showsTitlePagesSection: Bool {
        titleArt.isOffered
            || themeMusic.isOffered
            || advisoryAgePreference.isSupported
            || spoilers.showsSettings
    }

    private var titlePagesSection: some View {
        let showTitleArt = titleArt.isOffered
        let showThemeMusic = themeMusic.isOffered
        let showAdvisory = advisoryAgePreference.isSupported
        let showSpoilers = spoilers.showsSettings

        return TheatreGlassSection(
            title: .settingsSectionTitlePages,
            footer: titlePagesFooter
        ) {
            if showTitleArt {
                TheatreGlassToggleRow(
                    title: .settingsControlTitleArt,
                    subtitle: .settingsTitleArtFooter,
                    isOn: Binding(
                        get: { titleArt.showsTitleArt },
                        set: { titleArt.setShowTitleArt($0) }
                    )
                )
                .disabled(!titleArt.allowsEditing)

                Toggle(isOn: Binding(
                    get: { titleArt.appliesToAllDevices },
                    set: { titleArt.setAppliesToAllDevices($0) }
                )) {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "arrow.turn.down.right")
                            .flipsForRightToLeftLayoutDirection(true)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(.settingsInterfaceApplyToAllDevices)
                                .fontWeight(.medium)
                            Text(.settingsInterfaceApplyToAllDevicesSubtitle)
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                }
                .siloSettingsSwitchStyle()
                .padding(.leading, 22)
                .padding(.trailing, 14)
                .padding(.bottom, 10)
                .frame(minHeight: 44)
                .disabled(!titleArt.allowsEditing)
            }

            if showThemeMusic {
                if showTitleArt { TheatreGlassDivider() }
                TheatreGlassSegmentedRow(
                    title: .settingsThemeMusicTitle,
                    subtitle: .settingsThemeMusicCaption,
                    options: ThemeMusicMode.allCases.map {
                        TheatreGlassSegmentedOption(id: $0, label: $0.label)
                    },
                    selection: Binding(
                        get: { themeMusic.mode },
                        set: { themeMusic.setMode($0) }
                    )
                )
                .disabled(!themeMusic.allowsEditing)
            }

            if showAdvisory {
                if showTitleArt || showThemeMusic { TheatreGlassDivider() }
                TheatreGlassToggleRow(
                    title: .settingsGeneralShowAdvisoryAge,
                    subtitle: .settingsGeneralShowAdvisoryAgeFooter,
                    isOn: Binding(
                        get: { advisoryAgePreference.showsAdvisoryAge },
                        set: { value in
                            Task { await advisoryAgePreference.setShowsAdvisoryAge(value) }
                        }
                    )
                )
                .disabled(!advisoryAgePreference.canEdit)
            }

            if showSpoilers {
                if showTitleArt || showThemeMusic || showAdvisory { TheatreGlassDivider() }
                TheatreGlassToggleRow(
                    title: .settingsManifestCatalogHideUnwatchedEpisodeImagesLabel,
                    isOn: Binding(
                        get: { spoilers.settings.hidesImages },
                        set: { spoilers.set(.images, to: $0) }
                    )
                )
                .disabled(!spoilers.allowsEditing)

                TheatreGlassDivider()

                TheatreGlassToggleRow(
                    title: .settingsManifestCatalogHideUnwatchedEpisodeOverviewsLabel,
                    isOn: Binding(
                        get: { spoilers.settings.hidesOverviews },
                        set: { spoilers.set(.overviews, to: $0) }
                    )
                )
                .disabled(!spoilers.allowsEditing)
            }
        }
    }

    private var titlePagesFooter: LocalizedStringResource? {
        var lines: [String] = []
        if spoilers.showsSettings {
            lines.append(AppLanguage.string(.settingsSpoilersFooter, locale: locale))
            if let status = spoilers.statusMessage { lines.append(status) }
            for setting in EpisodeSpoilerSetting.allCases {
                if let error = spoilers.writeErrors[setting.key] { lines.append(error) }
            }
        }
        if let err = titleArt.errorMessage ?? titleArt.readErrorMessage {
            lines.append(AppLanguage.string(err, locale: locale))
        }
        if let err = themeMusic.errorMessage {
            lines.append(AppLanguage.string(err, locale: locale))
        }
        if let err = advisoryAgePreference.writeError {
            lines.append(AppLanguage.string(err, locale: locale))
        }
        guard !lines.isEmpty else { return nil }
        return .verbatim(lines.joined(separator: "\n"))
    }
}
#endif
