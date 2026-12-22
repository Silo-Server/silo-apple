#if os(tvOS)
import SwiftUI

/// Theatre Glass tvOS Settings: unified 6-category split layout with a left
/// category rail, open translucent detail rows, green `#30D158` switches,
/// single-button inline segmented cycle rows, docked right-hand subtitle
/// preview, and a wrapping bottom contextual caption bar.
///
/// Focus model (`docs/tvos-focus.md`): one native graph with one preferred
/// owner. Each pane is a `.focusSection()`; vertical movement stays in-pane
/// and Left/Right bridges panes natively. Both panes give their entry target
/// user-initiated default priority: Right enters the top enabled detail row
/// and Left returns to the selected category. All modals mount as root
/// overlays so their focus graphs are fully isolated.
struct TVSettingsView: View {
    @State private var viewModel = SettingsViewModel()
    @State private var diagnosticsModel = DiagnosticsViewModel()
    @State private var launchPreferences = ProfileLaunchPreferences.shared
    @State private var showPlaybackAdvanced = false
    @State private var showPlaybackResetConfirm = false
    @State private var showSubtitleResetConfirm = false
    @State private var showLeaveWatchPartyConfirm = false
    @State private var showPrivacyPolicy = false
    @State private var showSourceCode = false
    @State private var showOpenSourceAcknowledgements = false
    @State private var selectedCategory: TVSettingsCategory = .general
    @State private var subtitlePreviewRange: SubtitleDynamicRange = .sdr
    @State private var activePicker: TVSettingsPickerRequest?
    @State private var pendingPickerFocus: TVSettingsDetailFocus?
    @State private var isRestoringDetailFocus = false
    @State private var preferredFocusOwner: FocusOwner = .rail
    @State private var preferredRailFocus: RailItem = .category(.general)
    @State private var preferredDetailFocus: TVSettingsDetailFocus = .generalProfileLaunch
    @FocusState private var railFocus: RailItem?
    @FocusState private var detailFocus: TVSettingsDetailFocus?
    @Environment(\.resetFocus) private var resetFocus
    @Namespace private var settingsFocusScope
    @Namespace private var railFocusScope
    @Namespace private var detailFocusScope
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale
    // The pane controls already observe their model and focus bindings.
    // Moving the caption or preferred focus needn't rebuild every control.
    private let paneInputs = TVFocusInputs()
    private let appleTVUserContext = AppleTVUserContext.current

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

            if showPlaybackAdvanced {
                TVPlaybackAdvancedOverlay(
                    viewModel: viewModel,
                    dismiss: dismissPlaybackAdvanced
                )
                .transition(.opacity)
                .zIndex(3)
            }

            if showPlaybackResetConfirm {
                TVSettingsConfirmationOverlay(
                    title: .settingsPlaybackResetForDeviceConfirmTitle,
                    message: .settingsPlaybackResetForDeviceConfirmMessage,
                    confirmTitle: .settingsSubtitlesResetConfirm,
                    cancel: dismissPlaybackResetConfirm,
                    confirm: confirmPlaybackReset
                )
                .transition(.opacity)
                .zIndex(4)
            }

            if showSubtitleResetConfirm {
                TVSettingsConfirmationOverlay(
                    title: .settingsSubtitlesResetStyleTitle,
                    message: .settingsSubtitlesResetStyleMessage,
                    confirmTitle: .settingsSubtitlesResetConfirm,
                    cancel: dismissSubtitleResetConfirm,
                    confirm: confirmSubtitleReset
                )
                .transition(.opacity)
                .zIndex(4)
            }

            if showLeaveWatchPartyConfirm {
                TVSettingsConfirmationOverlay(
                    title: .watchPartyOptionsLeave,
                    message: .settingsGeneralWatchPartySubtitle,
                    confirmTitle: .watchPartyOptionsLeave,
                    cancel: dismissLeaveWatchPartyConfirm,
                    confirm: confirmDisableWatchParty
                )
                .transition(.opacity)
                .zIndex(4)
            }

            if showPrivacyPolicy {
                TVPrivacyPolicyOverlay(dismiss: dismissPrivacyPolicy)
                    .transition(.opacity)
                    .zIndex(5)
            }

            if showSourceCode {
                TVURLQROverlay(
                    title: .settingsAboutSourceCode,
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    prompt: .settingsPrivacyPolicyScanPrompt,
                    url: SiloLegalLinks.sourceCode,
                    dismiss: dismissSourceCode
                )
                .transition(.opacity)
                .zIndex(5)
            }

            if showOpenSourceAcknowledgements {
                TVOpenSourceAcknowledgementsOverlay(
                    dismiss: dismissOpenSourceAcknowledgements
                )
                .transition(.opacity)
                .zIndex(6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear(perform: focusGeneralOnEntry)
        .task {
            await viewModel.loadSettings()
            await diagnosticsModel.load(profile: viewModel.activeProfile)
        }
        .onChange(of: railFocus) { _, focus in
            if let focus,
               !isModalPresented,
               !isRestoringDetailFocus {
                preferredFocusOwner = .rail
                preferredRailFocus = focus
            }

            // The pane previews whatever category rail focus rests on.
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
                syncSubtitlePreviewRange(for: focus)
            }
        }
    }

    private var isModalPresented: Bool {
        activePicker != nil
            || showPlaybackAdvanced
            || showPlaybackResetConfirm
            || showSubtitleResetConfirm
            || showLeaveWatchPartyConfirm
            || showPrivacyPolicy
            || showSourceCode
            || showOpenSourceAcknowledgements
    }

    private func syncSubtitlePreviewRange(for focus: TVSettingsDetailFocus) {
        switch focus {
        case .subtitleBrightnessSdr:
            subtitlePreviewRange = .sdr
        case .subtitleBrightnessHdr:
            subtitlePreviewRange = .hdr
        case .subtitleBrightnessDolbyVision:
            subtitlePreviewRange = .dolbyVision
        default:
            break
        }
    }

    /// Settings always enters through General. Assign concrete rail focus
    /// before tvOS runs first geometric resolution, then re-assert once both
    /// focus scopes mount.
    private func focusGeneralOnEntry() {
        selectedCategory = .general
        preferredFocusOwner = .rail
        preferredRailFocus = .category(.general)
        preferredDetailFocus = .generalProfileLaunch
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
        HStack(alignment: .top, spacing: 48) {
            rail
                .padding(.vertical, 20)
                .frame(width: 472)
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
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
        .safeAreaPadding(.top, 44)
        .safeAreaPadding(.bottom, 34)
    }

    // MARK: - Left rail (6 unified categories)

    private var rail: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(.settingsTitle)
                .font(.system(size: 46, weight: .bold))
                .foregroundStyle(Color.siloSettingsTextPrimary)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)

            profileRow
                .padding(.bottom, 18)

            ForEach(TVSettingsCategory.allCases) { category in
                categoryRow(category)
            }

            Spacer(minLength: 16)

            signOutRow
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .padding(.bottom, 12)
    }

    private var profileRow: some View {
        Button(action: router.switchProfile) {
            HStack(spacing: 16) {
                ProfileAvatarView(
                    avatar: viewModel.profileAvatar,
                    imageUrl: viewModel.profileAvatarImageUrl,
                    name: viewModel.displayName,
                    size: 62
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.displayName)
                        .font(.system(size: 26, weight: .semibold))
                        .lineLimit(1)
                    Text(viewModel.accountSubtitle)
                        .font(.system(size: 18))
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
            HStack(spacing: 15) {
                Image(systemName: category.icon)
                    .font(.system(size: 21, weight: .medium))
                    .frame(width: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(category.title)
                        .font(.system(size: 24, weight: .medium))
                        .lineLimit(1)

                    Text(category.subtitle)
                        .font(.system(size: 15.5))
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

    private var signOutRow: some View {
        Button {
            router.signOutAndReset()
        } label: {
            HStack(spacing: 15) {
                Image(systemName: "rectangle.portrait.and.arrow.right")
                    .font(.system(size: 21, weight: .medium))
                    .frame(width: 32)
                Text(.settingsSignOut)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsRailRowStyle(isDestructive: true))
        .focused($railFocus, equals: .signOut)
    }

    // MARK: - Focus & Modal Transitions

    private func enterDetailPane(for category: TVSettingsCategory) {
        selectedCategory = category
        preferredFocusOwner = .detail
        let initialFocus = initialDetailFocus(for: category)
        preferredDetailFocus = initialFocus
        restoreDetailFocus(to: initialFocus)
        railFocus = nil
        detailFocus = initialFocus
    }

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

    /// Always returns an enabled focusable row for every category.
    private func initialDetailFocus(for category: TVSettingsCategory) -> TVSettingsDetailFocus {
        switch category {
        case .general:
            return .generalProfileLaunch
        case .appearance:
            return .appearanceHome
        case .playback, .accountServer:
            return .top
        case .subtitles:
            if viewModel.prefs.serverUpgradeRequired || viewModel.subtitleMatchesSystemAppearance {
                return .subtitleUseDeviceSettings
            }
            return .top
        case .supportAbout:
            if diagnosticsModel.shouldShowSettings {
                if diagnosticsModel.canManageDiagnostics {
                    return .supportDiagnosticsDestination
                }
                if diagnosticsModel.featureState.isUploadAvailable && !diagnosticsModel.isWorking {
                    return .supportDiagnosticsSend
                }
            }
            return .supportPrivacyPolicy
        }
    }

    private func returnFocusToRail() {
        guard !isModalPresented, !isRestoringDetailFocus else { return }
        preferredFocusOwner = .rail
        preferredRailFocus = .category(selectedCategory)
        detailFocus = nil
        railFocus = .category(selectedCategory)
        resetFocus(in: railFocusScope)
    }

    private func presentModal(_ target: TVSettingsDetailFocus, show: () -> Void) {
        preferredFocusOwner = .detail
        preferredDetailFocus = target
        railFocus = nil
        detailFocus = nil
        withAnimation(.easeOut(duration: SiloTheme.fastDuration), show)
    }

    private func dismissModal(returnTo target: TVSettingsDetailFocus, hide: () -> Void) {
        withAnimation(.easeOut(duration: SiloTheme.fastDuration), hide)
        preferredFocusOwner = .detail
        preferredDetailFocus = target
        restoreDetailFocus(to: target)
    }

    private func presentPlaybackAdvanced() {
        presentModal(.playbackAdvanced) { showPlaybackAdvanced = true }
    }

    private func dismissPlaybackAdvanced() {
        dismissModal(returnTo: .playbackAdvanced) { showPlaybackAdvanced = false }
    }

    private func presentPlaybackResetConfirm() {
        presentModal(.playbackResetForDevice) { showPlaybackResetConfirm = true }
    }

    private func dismissPlaybackResetConfirm() {
        dismissModal(returnTo: .playbackResetForDevice) { showPlaybackResetConfirm = false }
    }

    private func confirmPlaybackReset() {
        dismissModal(returnTo: .playbackAdvanced) { showPlaybackResetConfirm = false }
        Task { await viewModel.resetPlaybackDeviceSettings() }
    }

    private func presentSubtitleResetConfirm() {
        presentModal(.subtitleResetStyle) { showSubtitleResetConfirm = true }
    }

    private func dismissSubtitleResetConfirm() {
        dismissModal(returnTo: .subtitleResetStyle) { showSubtitleResetConfirm = false }
    }

    private func confirmSubtitleReset() {
        dismissModal(returnTo: .subtitleResetStyle) { showSubtitleResetConfirm = false }
        Task { await viewModel.resetSubtitleStyle() }
    }

    private func presentLeaveWatchPartyConfirm() {
        presentModal(.generalWatchParty) { showLeaveWatchPartyConfirm = true }
    }

    private func dismissLeaveWatchPartyConfirm() {
        dismissModal(returnTo: .generalWatchParty) { showLeaveWatchPartyConfirm = false }
    }

    private func confirmDisableWatchParty() {
        ExperimentalFeature.watchParty.setEnabled(false)
        dismissModal(returnTo: .generalWatchParty) { showLeaveWatchPartyConfirm = false }
    }

    private func presentPrivacyPolicy() {
        presentModal(.supportPrivacyPolicy) { showPrivacyPolicy = true }
    }

    private func dismissPrivacyPolicy() {
        dismissModal(returnTo: .supportPrivacyPolicy) { showPrivacyPolicy = false }
    }

    private func presentSourceCode() {
        presentModal(.supportSourceCode) { showSourceCode = true }
    }

    private func dismissSourceCode() {
        dismissModal(returnTo: .supportSourceCode) { showSourceCode = false }
    }

    private func presentOpenSourceAcknowledgements() {
        presentModal(.supportAcknowledgements) { showOpenSourceAcknowledgements = true }
    }

    private func dismissOpenSourceAcknowledgements() {
        dismissModal(returnTo: .supportAcknowledgements) { showOpenSourceAcknowledgements = false }
    }

    private func presentPicker(_ request: TVSettingsPickerRequest) {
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

    private func exitSettingsToHome() {
        router.switchTab(to: .home)
    }

    // MARK: - Detail pane + Fixed 1-line Contextual Caption Bar

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            if selectedCategory == .subtitles {
                subtitlesSplitPane
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        paneHeader
                        paneContent
                            .padding(.top, 10)
                    }
                    .frame(maxWidth: 1080, alignment: .leading)
                    .padding(.bottom, 40)
                }
                .contentMargins(.horizontal, 24, for: .scrollContent)
                .contentMargins(.vertical, 10, for: .scrollContent)
                .clipped()
                .id(selectedCategory)
                .transition(.opacity)
            }

            TVSettingsContextualCaptionBar(
                text: activeCaptionText,
                hint: activeCaptionHint
            )
            .padding(.horizontal, 18)
        }
    }

    /// Two-column Subtitles pane: scrollable controls on the left, passive
    /// docked cinema preview on the right so every change updates live.
    private var subtitlesSplitPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            paneHeader
                .padding(.horizontal, 18)

            HStack(alignment: .top, spacing: 24) {
                ScrollView(.vertical, showsIndicators: false) {
                    TVFocusContent(inputs: paneInputs, context: locale) {
                        TVSubtitleSettingsPane(
                            viewModel: viewModel,
                            previewRange: $subtitlePreviewRange,
                            detailFocus: $detailFocus,
                            presentPicker: presentPicker,
                            presentResetConfirmation: presentSubtitleResetConfirm
                        )
                    }
                    .equatable()
                    .padding(.bottom, 40)
                }
                .contentMargins(.horizontal, 24, for: .scrollContent)
                .contentMargins(.vertical, 10, for: .scrollContent)
                .clipped()
                .frame(maxWidth: .infinity, alignment: .topLeading)

                TVDockedSubtitlePreviewCard(
                    appearance: viewModel.effectiveSubtitleAppearance,
                    offersBrightness: viewModel.offersSubtitleBrightness,
                    brightnessPercent: viewModel.effectiveSubtitleBrightness(for: subtitlePreviewRange),
                    previewRange: subtitlePreviewRange,
                    isLowLegibility: viewModel.subtitleAppearance.isLowLegibilityRisk
                        || (viewModel.offersSubtitleBrightness && viewModel.subtitleBrightness.isLowLegibilityRisk),
                    usesSystemCaptions: viewModel.subtitleMatchesSystemAppearance
                )
                .frame(width: 390)
                .padding(.top, 26)
                .padding(.trailing, 18)
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .id(TVSettingsCategory.subtitles)
        .transition(.opacity)
    }

    private var paneHeader: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(systemName: selectedCategory.icon)
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 62, height: 62)
                .background(
                    Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(selectedCategory.title)
                    .font(.system(size: 38, weight: .bold))
                    .foregroundStyle(Color.siloSettingsTextPrimary)

                Text(selectedCategory.subtitle)
                    .font(.system(size: 19))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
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
                viewModel: viewModel,
                detailFocus: $detailFocus,
                presentPicker: presentPicker,
                changePairedProfile: router.switchProfile,
                onRequestDisableWatchParty: presentLeaveWatchPartyConfirm
            )
        case .appearance:
            TVAppearanceSettingsPane(detailFocus: $detailFocus)
        case .playback:
            TVFocusContent(inputs: paneInputs, context: locale) {
                TVPlaybackSettingsPane(
                    viewModel: viewModel,
                    detailFocus: $detailFocus,
                    presentPicker: presentPicker,
                    presentAdvanced: presentPlaybackAdvanced,
                    presentResetConfirmation: presentPlaybackResetConfirm
                )
            }
            .equatable()
        case .subtitles:
            EmptyView()
        case .accountServer:
            accountServerPane
        case .supportAbout:
            TVSupportAboutSettingsPane(
                diagnosticsModel: diagnosticsModel,
                detailFocus: $detailFocus,
                presentPrivacyPolicy: presentPrivacyPolicy,
                presentAcknowledgements: presentOpenSourceAcknowledgements,
                presentSourceCode: presentSourceCode
            )
        }
    }

    // MARK: - Account & Server pane

    private var accountServerPane: some View {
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
                    Image(systemName: "person.2.fill")
                        .font(.system(size: 21, weight: .medium))
                    Text(.accountsTitle)
                        .font(.system(size: 25, weight: .medium))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 17, weight: .semibold))
                        .opacity(0.55)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($detailFocus, equals: .top)
        }
    }

    // MARK: - Passive 1-line Contextual Caption Derivation

    private var activeCaptionText: String? {
        if let focus = detailFocus {
            return caption(for: focus)
        }
        return AppLanguage.string(selectedCategory.subtitle, locale: locale)
    }

    private var activeCaptionHint: String? {
        guard detailFocus != nil else { return nil }
        return AppLanguage.string(.settingsPickerMenuToClose, locale: locale)
    }

    private func caption(for focus: TVSettingsDetailFocus) -> String {
        switch focus {
        case .top:
            switch selectedCategory {
            case .playback:
                return AppLanguage.string(.settingsPlaybackVideoQualityCaption, locale: locale)
            case .subtitles:
                return AppLanguage.string(.settingsSubtitlesLanguageFooter, locale: locale)
            case .accountServer:
                return AppLanguage.string(.settingsCategoryAccountServerSubtitle, locale: locale)
            default:
                return AppLanguage.string(selectedCategory.subtitle, locale: locale)
            }
        case .generalProfileLaunch:
            return AppLanguage.string(launchPreferences.behavior.tvDescription, locale: locale)
        case .generalAppleTVUser:
            let resource: LocalizedStringResource = appleTVUserContext.shouldStorePreferencesForCurrentUser
                ? .settingsGeneralPairingSeparateShort
                : .settingsGeneralPairingSharedShort
            return AppLanguage.string(resource, locale: locale)
        case .generalAppLanguage:
            return AppLanguage.string(.settingsGeneralAppLanguageFooter, locale: locale)
        case .generalMetadataLanguage:
            return AppLanguage.string(.settingsGeneralMetadataLanguageFooter, locale: locale)
        case .generalAudiobooks:
            return AppLanguage.string(.settingsGeneralAudiobooksSubtitle, locale: locale)
        case .generalWatchParty:
            return AppLanguage.string(.settingsGeneralWatchPartySubtitle, locale: locale)
        case .appearanceHome, .appearanceLibrary:
            return AppLanguage.string(.homeCustomizeSettingsDescription, locale: locale)
        case .appearancePosterSize:
            return AppLanguage.string(.settingsGeneralPosterSizeSyncsTv, locale: locale)
        case .appearanceTitleArtScope:
            return AppLanguage.string(.settingsInterfaceApplyToAllDevicesSubtitle, locale: locale)
        case .appearanceTitleArt:
            return AppLanguage.string(.settingsTitleArtFooter, locale: locale)
        case .appearanceThemeMusic:
            return AppLanguage.string(.settingsThemeMusicCaption, locale: locale)
        case .appearanceAdvisoryAge:
            return AppLanguage.string(.settingsGeneralShowAdvisoryAgeFooter, locale: locale)
        case .appearanceBlurThumbnails, .appearanceHideDescriptions:
            return AppLanguage.string(.settingsSpoilersFooter, locale: locale)
        case .playbackMaxBitrate, .playbackLearnedLimitReset:
            return AppLanguage.string(.settingsPlaybackVideoQualityCaption, locale: locale)
        case .playbackBufferingQualityMode:
            return AppLanguage.string(.settingsPlaybackBufferingAutoCaption, locale: locale)
        case .playbackConnectionSpeedTest:
            return viewModel.autoBudgetText
                ?? AppLanguage.string(.settingsPlaybackVideoQualityCaption, locale: locale)
        case .playbackAudioLanguage:
            return AppLanguage.string(.settingsManifestPlaybackAudioLanguageDescription, locale: locale)
        case .playbackNextEpisode:
            return AppLanguage.string(.settingsPlaybackNextEpisodeCaption, locale: locale)
        case .playbackIntroSkipMode:
            return AppLanguage.string(.settingsManifestPlaybackIntroSkipModeDescription, locale: locale)
        case .playbackSkipRecaps:
            return AppLanguage.string(.settingsManifestPlaybackAutoSkipRecapDescription, locale: locale)
        case .playbackSkipCredits:
            return AppLanguage.string(.settingsManifestPlaybackAutoSkipCreditsDescription, locale: locale)
        case .playbackStillWatching:
            return AppLanguage.string(.settingsManifestPlayerPassoutThresholdDescription, locale: locale)
        case .playbackVideoSkipBack, .playbackVideoSkipForward:
            return AppLanguage.string(.settingsSkipIntervalsFooterVideoAppleTv, locale: locale)
        case .playbackAudiobookSkipBack, .playbackAudiobookSkipForward:
            return AppLanguage.string(.settingsSkipIntervalsFooterAudiobook, locale: locale)
        case .playbackAdvanced:
            return AppLanguage.string(.settingsPlaybackAdvancedSubtitle, locale: locale)
        case .playbackResetForDevice:
            return AppLanguage.string(.settingsPlaybackResetForDeviceCaption, locale: locale)
        case .subtitleBehavior, .subtitleForced:
            return AppLanguage.string(.settingsSubtitlesLanguageFooter, locale: locale)
        case .subtitleUseDeviceSettings:
            return AppLanguage.string(.settingsSubtitlesFollowsSystemAppearanceAppleTv, locale: locale)
        case .subtitleFontSize, .subtitleFontFamily, .subtitleFontColor, .subtitleTextOpacity,
             .subtitleBackgroundStyle, .subtitleBackgroundOpacity, .subtitleBackgroundColor,
             .subtitleTextOutline, .subtitleOutlineColor, .subtitlePosition:
            return AppLanguage.string(.settingsSubtitlesAuthoredStyle, locale: locale)
        case .subtitleBrightnessSdr, .subtitleBrightnessHdr, .subtitleBrightnessDolbyVision:
            return AppLanguage.string(.settingsSubtitlesBrightnessFooter, locale: locale)
        case .subtitleThisDeviceOnly:
            let resource: LocalizedStringResource = viewModel.subtitleUsesDeviceOverride
                ? .settingsSubtitlesThisDeviceOnlyOnCaption
                : .settingsSubtitlesThisDeviceOnlyOffCaption
            return AppLanguage.string(resource, locale: locale)
        case .subtitleResetStyle:
            return AppLanguage.string(.settingsSubtitlesResetStyleMessage, locale: locale)
        case .supportDiagnosticsDestination, .supportDiagnosticsDebugLogging,
             .supportDiagnosticsConsent, .supportDiagnosticsSend, .supportDiagnosticsPending:
            return AppLanguage.string(diagnosticsModel.privacyDisclosure, locale: locale)
        case .supportPrivacyPolicy:
            return SiloLegalLinks.privacyPolicy.absoluteString
        case .supportAcknowledgements:
            return AppLanguage.string(.settingsOverviewAcknowledgementsSubtitle, locale: locale)
        case .supportSourceCode:
            return SiloLegalLinks.sourceCode.absoluteString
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
}

enum TVSettingsDetailFocus: Hashable {
    case top
    case generalProfileLaunch
    case generalAppleTVUser
    case generalAppLanguage
    case generalMetadataLanguage
    case generalAudiobooks
    case generalWatchParty
    case appearanceHome
    case appearanceLibrary(Int)
    case appearancePosterSize
    case appearanceTitleArt
    case appearanceTitleArtScope
    case appearanceThemeMusic
    case appearanceAdvisoryAge
    case appearanceBlurThumbnails
    case appearanceHideDescriptions
    case playbackMaxBitrate
    case playbackBufferingQualityMode
    case playbackLearnedLimitReset
    case playbackConnectionSpeedTest
    case playbackAudioLanguage
    case playbackNextEpisode
    case playbackIntroSkipMode
    case playbackSkipRecaps
    case playbackSkipCredits
    case playbackStillWatching
    case playbackVideoSkipBack
    case playbackVideoSkipForward
    case playbackAudiobookSkipBack
    case playbackAudiobookSkipForward
    case playbackAdvanced
    case playbackResetForDevice
    case subtitleBehavior
    case subtitleForced
    case subtitleUseDeviceSettings
    case subtitleFontSize
    case subtitleFontFamily
    case subtitleFontColor
    case subtitleTextOpacity
    case subtitleBackgroundStyle
    case subtitleBackgroundOpacity
    case subtitleBackgroundColor
    case subtitleTextOutline
    case subtitleOutlineColor
    case subtitlePosition
    case subtitleBrightnessSdr
    case subtitleBrightnessHdr
    case subtitleBrightnessDolbyVision
    case subtitleThisDeviceOnly
    case subtitleResetStyle
    case supportDiagnosticsDestination
    case supportDiagnosticsDebugLogging
    case supportDiagnosticsConsent
    case supportDiagnosticsSend
    case supportDiagnosticsPending(String)
    case supportPrivacyPolicy
    case supportAcknowledgements
    case supportSourceCode
}

// MARK: - Unified 6 TV Categories

enum TVSettingsCategory: String, CaseIterable, Identifiable {
    case general
    case appearance
    case playback
    case subtitles
    case accountServer
    case supportAbout

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .general:       return .settingsCategoryGeneral
        case .appearance:    return .settingsCategoryAppearance
        case .playback:      return .settingsCategoryPlayback
        case .subtitles:     return .settingsCategorySubtitles
        case .accountServer: return .settingsCategoryAccountServer
        case .supportAbout:  return .settingsCategorySupportAbout
        }
    }

    var subtitle: LocalizedStringResource {
        switch self {
        case .general:       return .settingsCategoryGeneralSubtitle
        case .appearance:    return .settingsCategoryAppearanceSubtitle
        case .playback:      return .settingsCategoryPlaybackSubtitle
        case .subtitles:     return .settingsCategorySubtitlesSubtitle
        case .accountServer: return .settingsCategoryAccountServerSubtitle
        case .supportAbout:  return .settingsCategorySupportAboutSubtitle
        }
    }

    var icon: String {
        switch self {
        case .general:       return "gearshape.fill"
        case .appearance:    return "rectangle.3.group.fill"
        case .playback:      return "play.fill"
        case .subtitles:     return "captions.bubble.fill"
        case .accountServer: return "person.2.fill"
        case .supportAbout:  return "info.circle.fill"
        }
    }
}
#endif
