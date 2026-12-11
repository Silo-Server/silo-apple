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
    @State private var notInterested = NotInterestedListModel()
    /// Set once the server reports the Not interested list.
    @State private var showsNotInterested = false
    /// The row a title was opened from in the Not interested pane, to focus
    /// again when that title's page pops back to Settings.
    @State private var notInterestedReturn: NotInterestedReturn?
    @State private var showPrivacyPolicy = false
    @State private var showOpenSourceAcknowledgements = false
    @State private var selectedCategory: TVSettingsCategory = .general
    @State private var activePicker: TVSettingsPickerRequest?
    @State private var pendingPickerFocus: TVSettingsDetailFocus?
    @State private var isRestoringDetailFocus = false
    /// The last Not interested row left while focus was being restored, when
    /// the rail is still disabled: return to it once the restore settles.
    @State private var returnsToRailAfterRestore = false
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
        .onAppear(perform: focusOnEntry)
        .task {
            await viewModel.loadSettings()
            await diagnosticsModel.load(profile: viewModel.activeProfile)
        }
        // An unanswered check keeps the entry as it was, so a dropped read
        // never hides it while it is open.
        .task {
            if let supported = await SiloAPI.shared.notInterestedListSupported() {
                showsNotInterested = supported
            }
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
        // Right from the rail enters the list's first control, which only
        // exists once the list has loaded.
        .onChange(of: notInterestedEntryFocus) { _, entry in
            if selectedCategory == .notInterested, preferredFocusOwner == .rail {
                preferredDetailFocus = entry ?? .top
            }
        }
        // The server stopped offering the list: leave its category the way
        // Diagnostics does.
        .onChange(of: showsNotInterested) { _, isVisible in
            guard !isVisible else { return }
            notInterestedReturn = nil
            if preferredRailFocus == .category(.notInterested) {
                preferredRailFocus = .category(.general)
            }
            if selectedCategory == .notInterested {
                selectedCategory = .general
                if preferredFocusOwner == .detail {
                    preferredFocusOwner = .rail
                    detailFocus = nil
                    railFocus = .category(.general)
                } else if railFocus == .category(.notInterested) {
                    railFocus = .category(.general)
                }
            }
        }
    }

    /// A picker or full-screen overlay owns focus. The sign-out
    /// confirmation (`AccountRemovalConfirmationModifier`) disables the
    /// screen from the app's root instead; once it closes, focus returns to
    /// Sign Out (the rail's remembered control).
    private var isModalPresented: Bool {
        activePicker != nil || showPrivacyPolicy || showOpenSourceAcknowledgements
    }

    /// Returning from a title opened in the Not interested pane lands on its
    /// row again; every other entry goes through General.
    /// A return is honoured only at the stack depth the title was opened
    /// from, so Settings reached again any other way starts at General.
    private func focusOnEntry() {
        let pending = notInterestedReturn
        notInterestedReturn = nil
        guard let pending, showsNotInterested, router.path.count == pending.depth else {
            focusGeneralOnEntry()
            return
        }
        selectedCategory = .notInterested
        preferredRailFocus = .category(.notInterested)
        // The title may have been cleared from its own page meanwhile.
        guard let target = notInterestedReturnTarget(pending) else {
            preferredFocusOwner = .rail
            preferredDetailFocus = .top
            detailFocus = nil
            railFocus = .category(.notInterested)
            return
        }
        preferredFocusOwner = .detail
        preferredDetailFocus = target
        railFocus = nil
        restoreDetailFocus(to: target)
    }

    /// The opened row if it is still listed, else the row now in its place
    /// (or the last row), else the pane's Retry, else nil for the rail.
    private func notInterestedReturnTarget(_ pending: NotInterestedReturn) -> TVSettingsDetailFocus? {
        let items = notInterested.items
        if items.contains(where: { $0.contentId == pending.contentId }) {
            return .notInterestedOpen(pending.contentId)
        }
        if !items.isEmpty {
            return .notInterestedOpen(items[min(pending.index, items.count - 1)].contentId)
        }
        return notInterestedEntryFocus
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
        // Nothing to focus while the list loads or is empty.
        if category == .notInterested, notInterestedEntryFocus == nil { return }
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
            if returnsToRailAfterRestore {
                returnsToRailAfterRestore = false
                returnFocusToRail()
            }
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
        if category == .notInterested {
            return notInterestedEntryFocus ?? .top
        }
        return .top
    }

    /// The Not interested pane's first control, nil when it has none.
    private var notInterestedEntryFocus: TVSettingsDetailFocus? {
        if let first = notInterested.items.first { return .notInterestedOpen(first.contentId) }
        if notInterested.phase == .failed { return .notInterestedRetry }
        if notInterested.loadMoreFailed { return .notInterestedLoadMore }
        return nil
    }

    private func openNotInterestedTitle(_ item: BrowseItem) {
        notInterestedReturn = NotInterestedReturn(
            contentId: item.contentId,
            index: notInterested.items.firstIndex(where: { $0.contentId == item.contentId }) ?? 0,
            depth: router.path.count
        )
        router.navigate(to: .itemDetail(browseItem: item))
    }

    /// The focused Not interested row left the list.
    private func moveNotInterestedFocus(to target: TVSettingsDetailFocus?) {
        guard let target else {
            if isRestoringDetailFocus {
                returnsToRailAfterRestore = true
            } else {
                returnFocusToRail()
            }
            return
        }
        returnsToRailAfterRestore = false
        preferredDetailFocus = target
        restoreDetailFocus(to: target)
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
        case .notInterested:
            TVNotInterestedSettingsPane(
                model: notInterested,
                detailFocus: $detailFocus,
                // A title opened from the pane covers it; `focusOnEntry` places
                // focus when that title pops back.
                ownsFocus: preferredFocusOwner == .detail && notInterestedReturn == nil,
                open: openNotInterestedTitle,
                moveFocus: moveNotInterestedFocus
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

    private struct NotInterestedReturn {
        let contentId: String
        /// The row's place when it was opened, for the neighbour that takes
        /// its place if it was cleared.
        let index: Int
        /// `router.path.count` with Settings on top.
        let depth: Int
    }

    private var visibleCategories: [TVSettingsCategory] {
        TVSettingsCategory.allCases.filter { category in
            switch category {
            case .diagnostics: diagnosticsModel.shouldShowSettings
            case .notInterested: showsNotInterested
            default: true
            }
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
    case serverPrivacyPolicy
    case serverOpenSourceLicenses
    case serverExperimental(ExperimentalFeature)
    case notInterestedOpen(String)
    case notInterestedRestore(String)
    case notInterestedRetry
    case notInterestedLoadMore
}

// MARK: - Categories

enum TVSettingsCategory: String, CaseIterable, Identifiable {
    case general
    case notInterested
    case playback
    case subtitles
    case diagnostics
    case server

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .general: return .settingsGeneral
        case .notInterested: return .settingsNotInterestedTitle
        case .playback: return .settingsPlayback
        case .subtitles: return .settingsSubtitles
        case .diagnostics: return .settingsDiagnostics
        case .server: return .settingsCategoryServer
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .notInterested: return "hand.thumbsdown"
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
        case .notInterested:
            return .settingsNotInterestedDescription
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
        case .notInterested: return .settingsNotInterestedSummary
        case .playback: return .settingsRailDescriptionPlayback
        case .subtitles: return .settingsRailSubtitles
        case .diagnostics: return .settingsRailDiagnostics
        case .server: return .settingsRailServer
        }
    }

}
#endif
