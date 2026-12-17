#if os(iOS)
import SwiftUI
import UIKit

/// Theatre Glass Settings entry screen for iOS & iPadOS.
///
/// - iPhone & compact iPad layouts: searchable single-column overview of the
///   7 unified categories with active profile card and Sign Out.
/// - Regular-width iPad layouts: true 2-pane split layout with a persistent
///   left category rail + profile switcher alongside the active detail screen.
struct IOSSettingsOverview: View {
    let viewModel: SettingsViewModel
    let diagnosticsModel: DiagnosticsViewModel
    let uiCustomization: UICustomizationPreferences

    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale

    @State private var navPrefs = AppNavPreferences.shared
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var accountSignIn = AccountSignInModel.live()
    @State private var downloadManager = DownloadManager.shared
    @State private var searchText = ""
    @State private var selectedCategory: AppleSettingsCategory = .general

    var body: some View {
        let _ = locale
        GeometryReader { proxy in
            if usesTwoPaneSplit(for: proxy.size.width) {
                iPadSplitLayout
            } else {
                mobileOverviewLayout
            }
        }
        .background { SettingsBackdrop() }
        .onAppear(perform: navPrefs.refresh)
        .task { await accountSignIn.load() }
        .onChange(of: downloadManager.showsDownloads) { _, available in
            if !available && selectedCategory == .downloads {
                selectedCategory = .general
            }
        }
    }

    private func usesTwoPaneSplit(for width: CGFloat) -> Bool {
        horizontalSizeClass == .regular && width >= 720
    }

    // MARK: - iPadOS / Unfolded Duo 2-Pane Split Layout

    /// Embedded directly in the outer tab `NavigationStack` (never nested
    /// inside a second `NavigationStack`, which breaks iPad push transitions
    /// and hides the outer Back button). Sub-routes inside the detail pane
    /// push cleanly onto the outer stack.
    private var iPadSplitLayout: some View {
        HStack(spacing: 0) {
            iPadRail
                .frame(width: 280)

            Rectangle()
                .fill(Color.siloSettingsDivider)
                .frame(width: 1)
                .ignoresSafeArea(edges: .bottom)

            VStack(alignment: .leading, spacing: 0) {
                iPadDetailHeader(for: selectedCategory)

                // The tab already owns the navigation path, including Back to the
                // screen that opened Settings and any links in this detail pane.
                detailView(for: selectedCategory, isTwoPane: true)
                    .environment(\.isTwoPaneSettingsDetail, true)
                    .id(selectedCategory)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { SettingsBackdrop() }
        .navigationTitle(Text(.settingsTitle))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
    }

    private func iPadDetailHeader(for category: AppleSettingsCategory) -> some View {
        HStack(spacing: 12) {
            TheatreGlassIconChip(
                systemImage: category.systemImage,
                isHighlighted: true,
                size: 34
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
                Text(category.subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var iPadRail: some View {
        VStack(alignment: .leading, spacing: 14) {
            profileCard(compact: true)
                .padding(.top, 10)

            SettingsSearchField(text: $searchText)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    if matchingCategories.isEmpty {
                        ContentUnavailableView.search
                            .padding(.vertical, 28)
                    } else {
                        ForEach(matchingCategories) { category in
                            iPadRailRow(category)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDismissesKeyboard(.interactively)

            Spacer(minLength: 4)

            if matchesSignOut {
                Button(role: .destructive) {
                    router.signOutAndReset()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(.settingsSignOut)
                            .font(.system(size: 14, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Color.siloSettingsDanger)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.siloSettingsDanger.opacity(0.085), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.siloSettingsDanger.opacity(0.18), lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .background(Color.black.opacity(0.24).ignoresSafeArea())
    }

    private func iPadRailRow(_ category: AppleSettingsCategory) -> some View {
        let isSelected = selectedCategory == category
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                selectedCategory = category
            }
        } label: {
            HStack(spacing: 11) {
                TheatreGlassIconChip(
                    systemImage: category.systemImage,
                    isHighlighted: isSelected,
                    size: 28
                )
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(category.title)
                        .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : Color.siloSettingsTextPrimary)
                        .lineLimit(1)
                    Text(category.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(isSelected ? Color.siloSettingsTextSecondary : Color.siloSettingsTextTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.white.opacity(0.10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - iPhone / Compact Overview Layout

    private var mobileOverviewLayout: some View {
        TheatreGlassScrollPage {
            profileCard(compact: false)

            SettingsSearchField(text: $searchText)

            if matchingCategories.isEmpty && !matchesSignOut {
                ContentUnavailableView.search
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
            } else {
                if !matchingCategories.isEmpty {
                    TheatreGlassSection {
                        ForEach(Array(matchingCategories.enumerated()), id: \.element.id) { index, category in
                            if index > 0 {
                                TheatreGlassDivider(inset: 54)
                            }
                            TheatreGlassNavigationRow(
                                title: category.title,
                                subtitle: category.subtitle,
                                systemImage: category.systemImage,
                                value: summaryValue(for: category)
                            ) {
                                detailView(for: category, isTwoPane: false)
                            }
                        }
                    }
                }

                if matchesSignOut {
                    TheatreGlassSection {
                        TheatreGlassActionRow(
                            title: .settingsSignOut,
                            systemImage: "rectangle.portrait.and.arrow.right",
                            isDestructive: true
                        ) {
                            router.signOutAndReset()
                        }
                    }
                }
            }
        }
        .settingsPage(title: .settingsTitle)
        .siloNavigationTitleDisplayMode(.large)
        .siloToolbarColorSchemeDark()
    }

    // MARK: - Shared Profile Card & Destination Routing

    private func profileCard(compact: Bool) -> some View {
        Button(action: switchProfile) {
            HStack(spacing: compact ? 11 : 13) {
                ProfileAvatarView(
                    avatar: viewModel.activeProfile?.avatarEmoji,
                    imageUrl: viewModel.activeProfile?.avatarImageUrl,
                    name: viewModel.displayName,
                    size: compact ? 38 : 48
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(viewModel.displayName)
                            .font(.system(size: compact ? 14.5 : 16, weight: .semibold))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                            .lineLimit(1)

                        if viewModel.userInfo?.isAdmin == true {
                            Text(.settingsAccountAdmin)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.siloSettingsTextSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.085), in: Capsule())
                        }
                    }

                    Text(verbatim: viewModel.accountSubtitleLine)
                        .font(.system(size: compact ? 11.5 : 12.5))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Image(systemName: "chevron.forward")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.siloSettingsTextTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, compact ? 12 : 14)
            .padding(.vertical, compact ? 10 : 13)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(Color.siloSettingsGlass)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
            }
            .overlay(alignment: .top) {
                LinearGradient(
                    colors: [Color.siloSettingsGlassSpecular, Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 1.5)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(.menuSwitchProfile))
    }

    @ViewBuilder
    private func detailView(for category: AppleSettingsCategory, isTwoPane: Bool) -> some View {
        switch category {
        case .general:
            GeneralSettingsView(viewModel: viewModel)
        case .appearance:
            InterfaceCustomizationView()
        case .playback:
            PlaybackSettingsView(viewModel: viewModel)
        case .subtitles:
            SubtitleSettingsView(viewModel: viewModel)
        case .downloads:
            DownloadStoreGate(onBack: isTwoPane ? { selectedCategory = .general } : nil) {
                DownloadsSettingsView()
            }
        case .accountServer:
            AccountAndServerSettingsView(
                viewModel: viewModel,
                accountSignIn: accountSignIn,
                onSwitchProfile: switchProfile
            )
        case .supportAbout:
            SupportAndAboutSettingsView(
                diagnosticsModel: diagnosticsModel,
                profile: viewModel.activeProfile
            )
        }
    }

    private func summaryValue(for category: AppleSettingsCategory) -> LocalizedStringResource? {
        switch category {
        case .general:
            return launchPreferences.behavior.title
        case .appearance:
            return uiCustomization.cardPresentation.posterSize.title
        case .playback:
            return .verbatim(viewModel.preferredQualityLabel)
        case .subtitles:
            return .verbatim(viewModel.subtitleLanguageName)
        case .downloads:
            return nil
        case .accountServer:
            return .verbatim(viewModel.serverDisplayName)
        case .supportAbout:
            return .verbatim(SettingsViewModel.versionString)
        }
    }

    private func switchProfile() {
        router.switchProfile()
    }

    // MARK: - Unified Category Search

    private var availableCategories: [AppleSettingsCategory] {
        AppleSettingsCategory.allCases.filter { category in
            if category == .downloads {
                return downloadManager.showsDownloads
            }
            return true
        }
    }

    private var matchingCategories: [AppleSettingsCategory] {
        availableCategories.filter { matches(category: $0) }
    }

    private func matches(category: AppleSettingsCategory) -> Bool {
        switch category {
        case .general:
            return matches(
                .settingsSearchIosTermsGeneral,
                "general", "profile", "selection", "launch", "startup", "automatic",
                "every time", "hours", "who's watching", "pin", "language", "metadata",
                "audiobooks", "watch party", "features"
            ) || matches(.settingsSearchIosTermsAudiobooks, "audiobooks", "navigation", "library")
        case .appearance:
            return matches(
                .settingsSearchIosTermsInterface,
                "appearance", "interface", "home", "rows", "cards", "posters", "poster size",
                "title art", "theme music", "theme song", "advisory", "age", "ratings",
                "spoilers", "blur", "thumbnails", "descriptions"
            )
        case .playback:
            return matches(
                .settingsSearchIosTermsPlayback,
                "playback", "quality", "resolution", "bitrate", "buffering", "speed",
                "limit", "cellular", "mobile data", "audio", "hdr", "dolby vision",
                "atmos", "lossless", "buffer ahead", "deinterlacing", "episodes",
                "next episode", "auto-play", "skipping", "intros", "recaps", "credits",
                "still watching", "skip interval", "rewind", "fast forward",
                "background playback", "advanced", "reset"
            )
        case .subtitles:
            return matches(
                .settingsSearchIosTermsSubtitles,
                "subtitles", "captions", "language", "behavior", "mode", "forced",
                "appearance", "font", "color", "opacity", "background", "outline",
                "position", "brightness", "sdr", "hdr", "dolby vision", "system captions"
            )
        case .downloads:
            return matches(
                .settingsSearchIosTermsDownloads,
                "downloads", "offline", "wi-fi", "quality", "watched", "cleanup",
                "subscriptions", "storage", "limit"
            )
        case .accountServer:
            return matches(
                .settingsSearchIosTermsConnection,
                "account", "server", "connection", "servers", "accounts",
                viewModel.serverDisplayName
            ) || matches(
                .settingsSearchIosTermsSignInTv,
                "sign in a tv", "sign in a device", "approve", "tv", "apple tv", "code", "device"
            ) || (
                accountSignIn.showsEntry && matches(
                    .settingsSearchIosTermsAccountSignIn,
                    "sign-in", "sign in", "provider", "sso", "single sign-on", "external"
                )
            )
        case .supportAbout:
            return (
                diagnosticsModel.shouldShowSettings && matches(
                    .settingsSearchTermsDiagnostics,
                    "diagnostics", "support", "reports", "debug", "crash"
                )
            ) || matches(
                .settingsSearchIosTermsAbout,
                "support", "about", "version", SettingsViewModel.versionString,
                "privacy", "policy", "open source", "licenses", "acknowledgements",
                "source code", "AGPL", "credits", "attribution", "TMDB"
            )
        }
    }

    private var matchesSignOut: Bool {
        matches(.settingsSearchTermsSignOut, "sign out", "account")
    }

    private func matches(_ catalogTerms: LocalizedStringResource, _ terms: String...) -> Bool {
        guard let query else { return true }
        let translated = AppLanguage.string(catalogTerms, locale: locale)
            .split(whereSeparator: { ",、，،".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return Self.matches(query, terms + translated)
    }

    private var query: String? {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? nil : query
    }

    private static func matches(_ query: String, _ terms: [String]) -> Bool {
        terms.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}
#endif
