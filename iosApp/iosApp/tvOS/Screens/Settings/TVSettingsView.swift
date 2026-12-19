#if os(tvOS)
import SwiftUI

/// Skyline-styled tvOS settings: a two-pane layout instead of a stock
/// full-width `Form`. The left rail holds the profile card, the category
/// list, and Sign Out; the right pane renders the focused category's
/// controls inline. The pane follows rail focus live (like the system
/// Settings app's split screens), so there is no drill-in navigation.
/// Option pickers mount as root overlays so their focus graph is fully
/// isolated.
///
/// Focus model: one native graph with one preferred owner. Each pane is a
/// `.focusSection()`; vertical movement stays in-pane and Left/Right bridges
/// panes natively. Both panes give their entry target user-initiated default
/// priority: Right enters the top detail row and Left returns to the selected
/// category, regardless of the detail row's vertical position. The outer scope
/// chooses the active pane for entry and modal restoration (see docs/tvos-focus.md).
struct TVSettingsView: View {
    @State private var viewModel = SettingsViewModel()
    @State private var diagnosticsModel = DiagnosticsViewModel()
    @State private var experimental = ExperimentalFeatures.shared
    @State private var inboxes = SyncTVInboxes.shared
    @State private var showPrivacyPolicy = false
    @State private var showOpenSourceAcknowledgements = false
    @State private var showSyncPairing = false
    @State private var selectedCategory: TVSettingsCategory = .general
    @State private var activePicker: TVSettingsPickerRequest?
    @State private var pendingPickerFocus: TVSettingsDetailFocus?
    @State private var isRestoringDetailFocus = false
    @State private var preferredFocusOwner: FocusOwner = .rail
    @State private var preferredRailFocus: RailItem = .category(.general)
    @State private var preferredDetailFocus: TVSettingsDetailFocus = .top
    @FocusState private var railFocus: RailItem?
    @FocusState private var detailFocus: TVSettingsDetailFocus?
    @Environment(\.resetFocus) private var resetFocus
    @Namespace private var settingsFocusScope
    @Namespace private var railFocusScope
    @Namespace private var detailFocusScope
    @Environment(AppRouter.self) private var router
    /// The rail shows view-model text resolved in the app language; reading
    /// the locale re-renders it when it changes.
    @Environment(\.locale) private var locale

    var body: some View {
        let _ = locale
        ZStack {
            SettingsBackdrop()

            settingsContent

            if let activePicker {
                TVSettingsPickerSheet(
                    title: activePicker.title,
                    options: activePicker.options,
                    selection: activePicker.selection,
                    subtitlePreviewAppearance: activePicker.subtitlePreviewAppearance,
                    onDismiss: dismissPicker
                )
                .onDisappear(perform: restorePickerFocus)
                .zIndex(2)
            }

            if showPrivacyPolicy {
                TVPrivacyPolicyOverlay(dismiss: dismissPrivacyPolicy)
                    .transition(.opacity)
                    .zIndex(3)
            }

            if showOpenSourceAcknowledgements {
                TVOpenSourceAcknowledgementsOverlay(
                    dismiss: dismissOpenSourceAcknowledgements
                )
                .transition(.opacity)
                .zIndex(4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear(perform: focusGeneralOnEntry)
        .task {
            await viewModel.loadSettings()
            await diagnosticsModel.load(profile: viewModel.activeProfile)
            await inboxes.refresh()
        }
        .onChange(of: railFocus) { _, focus in
            if let focus,
               !isModalPresented,
               !isRestoringDetailFocus {
                preferredFocusOwner = .rail
                preferredRailFocus = focus
            }

            // The pane previews whatever category the rail focus rests on.
            // Profile / Sign Out keep the last category visible.
            if case .category(let category) = focus {
                preferredDetailFocus = initialDetailFocus(for: category)
                if category != selectedCategory {
                    withAnimation(.easeOut(duration: SiloTheme.normalDuration)) {
                        selectedCategory = category
                    }
                }
            }
        }
        .onChange(of: detailFocus) { _, focus in
            if let focus,
               !isModalPresented,
               !isRestoringDetailFocus {
                preferredDetailFocus = focus
                preferredFocusOwner = .detail
            }
        }
        .onChange(of: diagnosticsModel.shouldShowSettings) { _, isVisible in
            if !isVisible, selectedCategory == .diagnostics {
                selectedCategory = .general
            }
        }
        .fullScreenCover(isPresented: $showSyncPairing, onDismiss: {
            Task { await inboxes.refresh() }
            if selectedCategory == .server {
                detailFocus = .serverSync
            }
        }) {
            SyncTVView { accounts in
                showSyncPairing = false
                switch PairingSessionEnd(committed: accounts) {
                case .nothingSignedIn:
                    break
                case .openPicker:
                    router.skipsSingleProfilePicker = true
                    router.showProfileSelection()
                case .changeAccount:
                    router.showChangeAccount()
                }
            }
        }
    }

    /// A picker or full-screen overlay owns focus. The sign-out
    /// confirmation (`AccountRemovalConfirmationModifier`) disables the
    /// screen from the app's root instead; once it closes, focus returns to
    /// Sign Out (the rail's remembered control).
    private var isModalPresented: Bool {
        activePicker != nil || showPrivacyPolicy || showOpenSourceAcknowledgements || showSyncPairing
    }

    /// Settings always enters through General. Assign the concrete rail focus
    /// before tvOS performs its first geometric resolution, then re-assert it
    /// once the two focus scopes have mounted so the profile card cannot paint
    /// a simultaneous entry highlight.
    private func focusGeneralOnEntry() {
        selectedCategory = .general
        preferredFocusOwner = .rail
        preferredRailFocus = .category(.general)
        preferredDetailFocus = .generalAppleTVUser
        detailFocus = nil
        railFocus = .category(.general)

        Task { @MainActor in
            await Task.yield()
            guard !isModalPresented else { return }
            resetFocus(in: settingsFocusScope)
            resetFocus(in: railFocusScope)
            railFocus = .category(.general)
        }
    }

    private var settingsContent: some View {
        HStack(alignment: .top, spacing: 52) {
            rail
                .padding(.vertical, 24)
                .frame(width: 490)
                .disabled(isModalPresented || isRestoringDetailFocus)
                .defaultFocus(
                    $railFocus,
                    preferredFocusOwner == .detail ? .category(selectedCategory) : preferredRailFocus,
                    priority: .userInitiated
                )
                .prefersDefaultFocus(preferredFocusOwner == .rail, in: settingsFocusScope)
                .focusSection()
                .focusScope(railFocusScope)
                .onExitCommand(perform: exitSettingsToHome)

            detailPane
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .disabled(isModalPresented)
                .defaultFocus(
                    $detailFocus,
                    preferredDetailFocus,
                    priority: .userInitiated
                )
                .prefersDefaultFocus(preferredFocusOwner == .detail, in: settingsFocusScope)
                .focusSection()
                .focusScope(detailFocusScope)
                .onExitCommand(perform: returnFocusToRail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .focusScope(settingsFocusScope)
        .safeAreaPadding(.horizontal, SiloTheme.Skyline.safeAreaX)
        .safeAreaPadding(.top, 48)
        .safeAreaPadding(.bottom, 44)
    }

    // MARK: - Left rail

    private var rail: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(.settingsTitle)
                .font(.system(size: 48, weight: .bold))
                .foregroundStyle(Color.siloOnSurface)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

            profileRow
                .padding(.bottom, 22)

            ForEach(visibleCategories) { category in
                categoryRow(category)
            }

            Spacer(minLength: 24)

            signOutRow

            Text(verbatim: "Silo \(Self.versionString)")
                .font(.system(size: 18))
                .foregroundColor(.siloSecondaryText.opacity(0.7))
                .padding(.leading, 20)
                .padding(.top, 10)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.bottom, 24)
    }

    private var profileRow: some View {
        Button(action: router.switchProfile) {
            HStack(spacing: 18) {
                ProfileAvatarView(
                    avatar: viewModel.profileAvatar,
                    imageUrl: viewModel.profileAvatarImageUrl,
                    name: viewModel.displayName,
                    size: 68
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.displayName)
                        .font(.system(size: 27, weight: .semibold))
                        .lineLimit(1)
                    Text(viewModel.accountSubtitle)
                        .font(.system(size: 19))
                        .opacity(0.62)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.forward")
                    .font(.system(size: 17, weight: .semibold))
                    .opacity(0.5)
            }
        }
        .buttonStyle(TVSettingsRailRowStyle())
        .focused($railFocus, equals: .profile)
    }

    private func categoryRow(_ category: TVSettingsCategory) -> some View {
        Button {
            enterDetailPane(for: category)
        } label: {
            HStack(spacing: 16) {
                Image(systemName: category.icon)
                    .font(.system(size: 22, weight: .medium))
                    .frame(width: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text(category.title)
                        .font(.system(size: 25, weight: .medium))

                    Text(category.railDescription)
                        .font(.system(size: 16))
                        .opacity(0.62)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsRailRowStyle(
            isSelected: category == selectedCategory && railFocus != .signOut
        ))
        .focused($railFocus, equals: .category(category))
    }

    /// Signs out of the current account after the shared confirmation.
    private var signOutRow: some View {
        Button {
            router.signOutAndReset()
        } label: {
            HStack(spacing: 16) {
                Image(systemName: "rectangle.portrait.and.arrow.forward")
                    .font(.system(size: 22, weight: .medium))
                    .frame(width: 34)
                Text(.settingsSignOut)
                    .font(.system(size: 27, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsRailRowStyle(isDestructive: true))
        .focused($railFocus, equals: .signOut)
    }

    private func enterDetailPane(for category: TVSettingsCategory) {
        selectedCategory = category
        preferredFocusOwner = .detail
        let initialFocus = initialDetailFocus(for: category)
        preferredDetailFocus = initialFocus
        restoreDetailFocus(to: initialFocus)
        railFocus = nil
        detailFocus = initialFocus
    }

    /// Re-asserts `target` once the pane or overlay change has committed,
    /// holding `isRestoringDetailFocus` while the focus engine settles.
    private func restoreDetailFocus(to target: TVSettingsDetailFocus) {
        isRestoringDetailFocus = true
        Task { @MainActor in
            await Task.yield()
            resetFocus(in: settingsFocusScope)
            resetFocus(in: detailFocusScope)
            detailFocus = target
            try? await Task.sleep(for: .milliseconds(120))
            isRestoringDetailFocus = false
        }
    }

    private func initialDetailFocus(for category: TVSettingsCategory) -> TVSettingsDetailFocus {
        if category == .general {
            return .generalAppleTVUser
        }
        if category == .subtitles,
           viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance {
            return .subtitleUseDeviceSettings
        }
        return .top
    }

    private func returnFocusToRail() {
        guard !isModalPresented, !isRestoringDetailFocus else { return }
        preferredFocusOwner = .rail
        preferredRailFocus = .category(selectedCategory)
        detailFocus = nil
        railFocus = .category(selectedCategory)
        resetFocus(in: railFocusScope)
    }

    private func presentPrivacyPolicy() {
        preferredFocusOwner = .detail
        preferredDetailFocus = .serverPrivacyPolicy
        railFocus = nil
        detailFocus = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            showPrivacyPolicy = true
        }
    }

    private func dismissPrivacyPolicy() {
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            showPrivacyPolicy = false
        }
        preferredFocusOwner = .detail
        preferredDetailFocus = .serverPrivacyPolicy
        restoreDetailFocus(to: .serverPrivacyPolicy)
    }

    private func presentOpenSourceAcknowledgements() {
        preferredFocusOwner = .detail
        preferredDetailFocus = .serverOpenSourceLicenses
        railFocus = nil
        detailFocus = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            showOpenSourceAcknowledgements = true
        }
    }

    private func dismissOpenSourceAcknowledgements() {
        withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
            showOpenSourceAcknowledgements = false
        }
        preferredFocusOwner = .detail
        preferredDetailFocus = .serverOpenSourceLicenses
        restoreDetailFocus(to: .serverOpenSourceLicenses)
    }

    private func presentPicker(_ request: TVSettingsPickerRequest) {
        // Remove every underlying focus candidate in the same update that
        // mounts the modal. The picker then becomes the sole focus owner.
        preferredFocusOwner = .detail
        preferredDetailFocus = request.returnFocus
        railFocus = nil
        detailFocus = nil
        activePicker = request
    }

    private func dismissPicker() {
        guard let target = activePicker?.returnFocus else {
            activePicker = nil
            return
        }

        // Keep the rail out of the graph while SwiftUI removes the modal.
        // The exact row is restored from the overlay's onDisappear callback,
        // after its focus subtree has actually left the hierarchy.
        preferredFocusOwner = .detail
        preferredDetailFocus = target
        pendingPickerFocus = target
        isRestoringDetailFocus = true
        activePicker = nil
    }

    private func restorePickerFocus() {
        guard let target = pendingPickerFocus else { return }

        preferredFocusOwner = .detail
        preferredDetailFocus = target
        railFocus = nil
        detailFocus = nil
        resetFocus(in: settingsFocusScope)
        Task { @MainActor in
            await Task.yield()
            railFocus = nil
            resetFocus(in: settingsFocusScope)
            await Task.yield()
            detailFocus = nil
            await Task.yield()
            detailFocus = target
            try? await Task.sleep(for: .milliseconds(120))
            pendingPickerFocus = nil
            isRestoringDetailFocus = false
        }
    }

    /// TVMainTabView routes `.home` through `selectRoot`, which already pops
    /// to root; popping here as well would pop twice.
    private func exitSettingsToHome() {
        router.switchTab(to: .home)
    }

    // MARK: - Detail pane

    private var detailPane: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                paneHeader

                paneContent
                    .padding(.top, 18)
            }
            .frame(maxWidth: 1080, alignment: .leading)
            .padding(.bottom, 64)
        }
        // Keep focused row scaling and shadows inside a deliberate gutter
        // instead of letting the scroll view trim their rounded edges.
        .contentMargins(.horizontal, 18, for: .scrollContent)
        .scrollClipDisabled()
        // Rebuild the scroll view per category so it opens at the top.
        // Safe: selection only changes while focus is in the rail.
        .id(selectedCategory)
        .transition(.opacity)
    }

    private var paneHeader: some View {
        HStack(alignment: .center, spacing: 20) {
            Image(systemName: selectedCategory.icon)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 72, height: 72)
                .background(
                    Color.siloIconTile,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text(selectedCategory.title)
                    .font(.system(size: 42, weight: .bold))
                    .foregroundStyle(Color.siloOnSurface)

                Text(selectedCategory.blurb)
                    .font(.system(size: 20))
                    .foregroundStyle(Color.siloSecondaryText)
            }
        }
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var paneContent: some View {
        switch selectedCategory {
        case .general:
            TVGeneralSettingsPane(
                activeProfile: viewModel.activeProfile,
                detailFocus: $detailFocus,
                changePairedProfile: router.switchProfile
            )
        case .playback:
            TVPlaybackSettingsPane(
                viewModel: viewModel,
                detailFocus: $detailFocus,
                presentPicker: presentPicker
            )
        case .subtitles:
            TVSubtitleSettingsPane(
                viewModel: viewModel,
                detailFocus: $detailFocus,
                presentPicker: presentPicker
            )
        case .diagnostics:
            TVDiagnosticsSettingsPane(model: diagnosticsModel, detailFocus: $detailFocus)
        case .server:
            serverPane
        }
    }

    // MARK: - Server pane

    private var serverPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            TVSettingsSectionHeader(.settingsActiveServerHeaderTv)

            TVSettingsInfoRow(
                title: .settingsActiveServerServer,
                value: viewModel.serverDisplayName.isEmpty
                    ? .settingsActiveServerNotConfigured
                    : .verbatim(viewModel.serverDisplayName)
            )

            if !viewModel.serverUrl.isEmpty,
               viewModel.serverDisplayName != viewModel.serverUrl {
                TVSettingsInfoRow(title: .settingsActiveServerAddress, value: .verbatim(viewModel.serverUrl))
            }

            Button { router.navigate(to: .accounts) } label: {
                HStack(spacing: 16) {
                    Image(systemName: "person.2")
                        .font(.system(size: 22, weight: .medium))
                    Text(.accountsTitle)
                        .font(.system(size: 26))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 18, weight: .semibold))
                        .opacity(0.55)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($detailFocus, equals: .top)

            Button {
                let paired = SyncTVSyncStatus.hasLivePairing(in: inboxes.slots)
                let hasInvitations = !SyncTVSyncStatus.invitations(from: inboxes.slots).isEmpty
                if paired || hasInvitations || inboxes.failed || SyncTVSyncStatus.hasClosedPairing(in: inboxes.slots) {
                    router.navigate(to: .accounts)
                } else {
                    showSyncPairing = true
                }
            } label: {
                HStack(spacing: 16) {
                    Image(systemName: "lock.icloud")
                        .font(.system(size: 22, weight: .medium))
                    Text(.siloSyncTitle)
                        .font(.system(size: 26))
                    Spacer(minLength: 16)
                    Text(SyncTVSyncStatus.settingsValue(slots: inboxes.slots, refreshFailed: inboxes.failed))
                        .font(.system(size: 24))
                        .opacity(0.68)
                        .lineLimit(1)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 18, weight: .semibold))
                        .opacity(0.55)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($detailFocus, equals: .serverSync)

            TVSettingsSectionHeader(.settingsAboutHeaderTv)

            TVSettingsInfoRow(title: .settingsAboutAppVersion, value: .verbatim(Self.versionString))

            Button(action: presentPrivacyPolicy) {
                HStack(spacing: 16) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(size: 22, weight: .medium))
                    Text(.settingsAboutPrivacyPolicy)
                        .font(.system(size: 26))
                    Spacer(minLength: 0)
                    Image(systemName: "qrcode")
                        .font(.system(size: 18, weight: .semibold))
                        .opacity(0.55)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($detailFocus, equals: .serverPrivacyPolicy)

            Button(action: presentOpenSourceAcknowledgements) {
                HStack(spacing: 16) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 22, weight: .medium))
                    Text(.settingsAboutAcknowledgements)
                        .font(.system(size: 26))
                    Spacer(minLength: 0)
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 18, weight: .semibold))
                        .opacity(0.55)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($detailFocus, equals: .serverOpenSourceLicenses)

            TVSettingsSectionHeader(.settingsExperimentalExtraFeaturesHeaderTv)

            ForEach(ExperimentalFeature.allCases) { feature in
                TVSettingsToggleRow(
                    title: feature.title,
                    isOn: experimental.isEnabled(feature)
                ) {
                    feature.setEnabled(!experimental.isEnabled(feature))
                }
                .focused($detailFocus, equals: .serverExperimental(feature))
            }
        }
    }

    // MARK: - Rail model

    enum RailItem: Hashable {
        case profile
        case category(TVSettingsCategory)
        case signOut
    }

    private enum FocusOwner {
        case rail
        case detail
    }

    private var visibleCategories: [TVSettingsCategory] {
        TVSettingsCategory.allCases.filter { category in
            category != .diagnostics || diagnosticsModel.shouldShowSettings
        }
    }

    private static let versionString: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        guard let build = info?["CFBundleVersion"] as? String,
              !build.isEmpty,
              build != version else {
            return version
        }
        return "\(version) (\(build))"
    }()
}

enum TVSettingsDetailFocus: Hashable {
    case top
    case generalAppleTVUser
    case generalProfileLaunch
    case generalAdvisoryAge
    case generalPosterSize
    case generalTopMenu
    case playbackMaxBitrate
    case playbackBufferingQualityMode
    case playbackLearnedLimitReset
    case playbackConnectionSpeedTest
    case playbackAudioLanguage
    case playbackBufferAhead
    case playbackDeinterlaceMode
    case playbackDeinterlaceFieldRate
    case playbackStillWatching
    case playbackNextUpPrompt
    case playbackIntroSkipMode
    case playbackAutoPlayNext
    case playbackSkipCredits
    case playbackVideoSkipBack
    case playbackVideoSkipForward
    case playbackAudiobookSkipBack
    case playbackAudiobookSkipForward
    case subtitleBehavior
    case subtitleUseDeviceSettings
    case subtitleMetadataLanguage
    case subtitleFontSize
    case subtitleFontFamily
    case subtitleFontColor
    case subtitleTextOpacity
    case subtitleOutlineColor
    case subtitleBackgroundStyle
    case subtitleBackgroundOpacity
    case subtitleBackgroundColor
    case subtitlePosition
    case subtitleBrightnessSdr
    case subtitleBrightnessHdr
    case subtitleBrightnessDolbyVision
    case serverSync
    case serverPrivacyPolicy
    case serverOpenSourceLicenses
    case serverExperimental(ExperimentalFeature)
}

// MARK: - Categories

enum TVSettingsCategory: String, CaseIterable, Identifiable {
    case general
    case playback
    case subtitles
    case diagnostics
    case server

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .general: return .settingsGeneral
        case .playback: return .settingsPlayback
        case .subtitles: return .settingsSubtitles
        case .diagnostics: return .settingsDiagnostics
        case .server: return .settingsCategoryServer
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .playback: return "play.rectangle"
        case .subtitles: return "captions.bubble"
        case .diagnostics: return "stethoscope"
        case .server: return "server.rack"
        }
    }

    var blurb: LocalizedStringResource {
        switch self {
        case .general:
            return .settingsBlurbGeneralAppleTv
        case .playback:
            return .settingsBlurbPlaybackAppleTv
        case .subtitles:
            return .settingsBlurbSubtitles
        case .diagnostics:
            return .settingsBlurbDiagnostics
        case .server:
            return .settingsBlurbServerAppleTv
        }
    }

    var railDescription: LocalizedStringResource {
        switch self {
        case .general: return .settingsRailGeneral
        case .playback: return .settingsRailDescriptionPlayback
        case .subtitles: return .settingsRailSubtitles
        case .diagnostics: return .settingsRailDiagnostics
        case .server: return .settingsRailServer
        }
    }

}
#endif
