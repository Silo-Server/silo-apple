#if os(iOS)
import SwiftUI
import UIKit

/// Leave room for a phone-sized settings form beside the category list.
/// An unfolded Duo still has the phone idiom in both orientations.
enum SettingsSplitLayout {
    static func railWidth(width: CGFloat, regular: Bool, isPad: Bool) -> CGFloat? {
        guard regular else { return nil }
        if isPad { return width >= 720 ? 280 : nil }
        guard width >= 620 else { return nil }
        return min(264, max(212, (width * 0.32).rounded()))
    }
}

private struct ReturnToSettingsSplit: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Binding var pushedCategory: AppleSettingsCategory?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: Bool.self) { proxy in
            SettingsSplitLayout.railWidth(
                width: proxy.size.width, regular: horizontalSizeClass == .regular && !typeSize.isAccessibilitySize, isPad: false
            ) != nil
        } action: { expanded in
            if expanded && UIDevice.current.userInterfaceIdiom == .phone {
                pushedCategory = nil
            }
        }
    }
}

struct IOSSettingsOverview: View {
    let viewModel: SettingsViewModel
    let diagnosticsModel: DiagnosticsViewModel
    let uiCustomization: UICustomizationPreferences

    @Environment(AppRouter.self) private var router
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.locale) private var locale

    @State private var navPrefs = AppNavPreferences.shared
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var accountSignIn = AccountSignInModel.live()
    @State private var downloadManager = DownloadManager.shared
    @State private var gettingStarted = OnboardingFinishSetupStore.shared
    @State private var searchText = ""
    @State private var selectedCategory: AppleSettingsCategory?
    @State private var pushedCategory: AppleSettingsCategory?
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    var body: some View {
        let _ = locale
        GeometryReader { proxy in
            let railWidth = SettingsSplitLayout.railWidth(
                width: proxy.size.width, regular: horizontalSizeClass == .regular && !typeSize.isAccessibilitySize, isPad: isPad
            )
            Group {
                if let railWidth {
                    splitLayout(railWidth: railWidth, category: selectedCategory ?? .general)
                } else {
                    mobileOverviewLayout
                }
            }
            .onChange(of: railWidth != nil) { _, expanded in
                // Keep the selected page when the Duo changes displays.
                guard !isPad else { return }
                pushedCategory = expanded ? nil : selectedCategory
            }
        }
        .navigationDestination(item: $pushedCategory) { category in
            detailView(for: category, isTwoPane: false)
                // The overview no longer receives geometry changes while
                // this page covers it. Hand the selection back on unfold.
                .modifier(ReturnToSettingsSplit(pushedCategory: $pushedCategory))
        }
        .background { SettingsBackdrop() }
        .onAppear(perform: navPrefs.refresh)
        .task { await accountSignIn.load() }
        .onChange(of: downloadManager.showsDownloads) { _, available in
            if !available && selectedCategory == .downloads {
                selectedCategory = nil
                pushedCategory = nil
            }
        }
        .onChange(of: gettingStarted.isAvailable) { _, available in
            if !available && selectedCategory == .gettingStarted {
                selectedCategory = nil
                pushedCategory = nil
            }
        }
    }

    // MARK: - Expanded layout

    private func splitLayout(railWidth: CGFloat, category: AppleSettingsCategory) -> some View {
        HStack(spacing: 0) {
            categoryRail
                .frame(width: railWidth)

            Rectangle()
                .fill(Color.siloSettingsDivider)
                .frame(width: 1)
                .ignoresSafeArea(edges: .bottom)

            VStack(alignment: .leading, spacing: 0) {
                detailHeader(for: category)

                // The tab already owns the navigation path, including Back to the
                // screen that opened Settings and any links in this detail pane.
                detailView(for: category, isTwoPane: true)
                    .environment(\.isTwoPaneSettingsDetail, true)
                    .id(category)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { SettingsBackdrop() }
        .navigationTitle(Text(.settingsTitle))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
    }

    private func detailHeader(for category: AppleSettingsCategory) -> some View {
        HStack(spacing: 12) {
            TheatreGlassIconChip(
                systemImage: category.systemImage,
                isHighlighted: true,
                size: 34
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
                Text(category.subtitle)
                    .font(.callout)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var categoryRail: some View {
        VStack(alignment: .leading, spacing: isPad ? 14 : 10) {
            profileCard(compact: true)
                .padding(.top, 10)

            SettingsSearchField(text: $searchText)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    if matchingCategories.isEmpty && !matchesSignOut {
                        ContentUnavailableView.search
                            .padding(.vertical, 28)
                    } else {
                        ForEach(matchingCategories) { category in
                            categoryRow(category)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollDismissesKeyboard(.interactively)

            if isPad { Spacer(minLength: 4) }

            if matchesSignOut {
                Button(role: .destructive) {
                    router.signOutAndReset()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "rectangle.portrait.and.arrow.right")
                            .font(.callout.weight(.semibold))
                        Text(.settingsSignOut)
                            .font(.body.weight(.semibold))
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
        .padding(.horizontal, isPad ? 16 : 12)
        .padding(.bottom, isPad ? 16 : 10)
        .background(Color.black.opacity(0.24).ignoresSafeArea())
    }

    private func categoryRow(_ category: AppleSettingsCategory) -> some View {
        let isSelected = (selectedCategory ?? .general) == category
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
                        .font(.body.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.white : Color.siloSettingsTextPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if isPad {
                        Text(category.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(isSelected ? Color.siloSettingsTextSecondary : Color.siloSettingsTextTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, isPad ? 9 : 8)
            .frame(minHeight: 44)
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
                            Button {
                                selectedCategory = category
                                pushedCategory = category
                            } label: {
                                TheatreGlassNavigationLabel(
                                    title: category.title,
                                    subtitle: category.subtitle,
                                    systemImage: category.systemImage,
                                    value: summaryValue(for: category)
                                )
                            }
                            .buttonStyle(.plain)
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
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: compact ? 9 : 13) {
                    ProfileAvatarView(
                        avatar: viewModel.activeProfile?.avatarEmoji,
                        imageUrl: viewModel.activeProfile?.avatarImageUrl,
                        name: viewModel.displayName,
                        size: compact ? 32 : 48
                    )
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) { profileName }
                                .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 3) { profileName }
                        }
                        if !compact && !typeSize.isAccessibilitySize { accountLine }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.siloSettingsTextTertiary)
                        .accessibilityHidden(true)
                }
                if compact || typeSize.isAccessibilitySize { accountLine }
            }
            .multilineTextAlignment(.leading)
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
    private var profileName: some View {
        Text(viewModel.displayName)
            .font(.headline)
            .foregroundStyle(Color.siloSettingsTextPrimary)
            .fixedSize(horizontal: false, vertical: true)
        if viewModel.userInfo?.isAdmin == true {
            Text(.settingsAccountAdmin)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color.siloSettingsTextSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.085), in: Capsule())
        }
    }

    private var accountLine: some View {
        Text(verbatim: viewModel.accountSubtitleLine)
            .font(.subheadline)
            .foregroundStyle(Color.siloSettingsTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func detailView(for category: AppleSettingsCategory, isTwoPane: Bool) -> some View {
        switch category {
        case .gettingStarted:
            GettingStartedSettingsView(onOpenPlayback: { open(.playback, isTwoPane: isTwoPane) }, onOpenForYou: openForYou)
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
        case .gettingStarted:
            return nil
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

    /// Opens another category, as tapping it in the list does: selected in
    /// the split view, pushed on iPhone.
    private func open(_ category: AppleSettingsCategory, isTwoPane: Bool) {
        selectedCategory = category
        if !isTwoPane { pushedCategory = category }
    }

    /// For You stands in for the favorites picker, as in the introduction.
    private func openForYou() {
        router.popToRoot()
        router.switchTab(to: .recommendations)
    }

    // MARK: - Unified Category Search

    private var availableCategories: [AppleSettingsCategory] {
        AppleSettingsCategory.allCases.filter { category in
            if category == .downloads {
                return downloadManager.showsDownloads
            }
            if category == .gettingStarted {
                return gettingStarted.isAvailable
            }
            return true
        }
    }

    private var matchingCategories: [AppleSettingsCategory] {
        availableCategories.filter { matches(category: $0) }
    }

    private func matches(category: AppleSettingsCategory) -> Bool {
        switch category {
        case .gettingStarted:
            return matches(
                .onboardingGettingStartedSearchTerms,
                "getting started", "introduction", "welcome", "favorites", "setup"
            )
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
