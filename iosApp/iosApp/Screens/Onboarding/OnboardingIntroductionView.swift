import SwiftUI

#if !os(tvOS)
/// The compact introduction on iPhone, iPad and Mac: the welcome, then
/// the steps the server offers (How you watch prefilled with real values,
/// then Pick favorites, which opens the native picker), each with Not now
/// and Start watching. It never shows or mentions quality.
/// It replaces the multi-step tour on servers with `compact_flow`.
struct OnboardingIntroductionView: View {
    @State private var model: OnboardingIntroductionModel
    @State private var showsPicker = false
    /// Bring your watch history: read when its step shows, so the step can
    /// say where from, and kept for the import screen it opens.
    @State private var history = WatchHistoryImportModel()
    @State private var showsHistoryImport = false
    /// `answered` is true once the introduction ended (Start watching, the
    /// last step, or Skip went through). `openForYou` is never set now that
    /// Pick favorites has its own screen; the presenters keep handling it.
    let onClose: (_ answered: Bool, _ openForYou: Bool) -> Void

    init(marksShown: Bool, onClose: @escaping (_ answered: Bool, _ openForYou: Bool) -> Void) {
        _model = State(initialValue: OnboardingIntroductionModel(
            marksShown: marksShown, tasks: OnboardingFinishSetupStore.shared.tasksAvailable))
        self.onClose = onClose
    }

    var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loading:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    VStack(spacing: 16) {
                        Text(.onboardingIntroLoadFailed)
                            .multilineTextAlignment(.center)
                        Button(.commonRetry) { Task { await model.load() } }
                            .buttonStyle(.marquee(.glass, fullWidth: false))
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready, .finished, .finishedElsewhere:
                    content
                }
            }
            .background { SettingsBackdrop() }
            .navigationDestination(isPresented: $showsPicker) {
                FavoritesPickerView { _ in
                    // The picker answered the task; the step is done.
                    showsPicker = false
                    Task { if await model.stepFinished() { onClose(true, false) } }
                } onSkip: {
                    showsPicker = false
                    Task { if await model.notNow() { onClose(true, false) } }
                }
            }
            .navigationDestination(isPresented: $showsHistoryImport) {
                // Closing it finishes the step once something was imported
                // or turned on (see the onChange below); otherwise the step stays.
                WatchHistoryImportView(model: history) { _ in showsHistoryImport = false }
            }
            .toolbar {
                // An acknowledgment the administrator requires can't be closed.
                if !model.requireAck {
                    ToolbarItem(placement: .cancellationAction) {
                        // Closing is Skip. If the skip can't be saved the
                        // sheet still closes, and Home offers Finish setting up.
                        Button {
                            Task { onClose(await model.skip(), false) }
                        } label: {
                            Label(.onboardingIntroSkip, systemImage: "xmark")
                        }
                        .labelStyle(.iconOnly)
                        .disabled(model.isSaving)
                    }
                }
            }
        }
        .task { await model.load() }
        // Back from the import screen without Done: an import already
        // started still finishes the step.
        .onChange(of: showsHistoryImport) { _, showing in
            guard !showing, history.started, model.currentStep == .watchHistory else { return }
            Task { if await model.stepFinished() { onClose(true, false) } }
        }
        .task(id: model.currentStep) {
            if model.currentStep == .watchHistory, history.loadState == .loading { await history.load() }
        }
        // Another device finished first: nothing was saved here.
        .onChange(of: model.phase) { _, phase in
            // Another device finished first, or a resumed introduction had
            // no step left: close.
            if phase == .finishedElsewhere || phase == .finished { onClose(true, false) }
        }
        // A swipe down is Skip too. The gate has already closed the sheet
        // as unanswered; a skip that goes through retires that.
        .onDisappear {
            guard model.phase == .ready, !model.isSaving else { return }
            Task { if await model.skip() { onClose(true, false) } }
        }
        .interactiveDismissDisabled(model.isSaving || model.requireAck)
        .preferredColorScheme(.dark)
    }

    private var serverName: String {
        ServerRegistry.shared.activeServer?.displayName ?? ""
    }

    private var title: LocalizedStringResource {
        if let name = CurrentProfileStore.shared.profile?.name, !name.isEmpty {
            return .onboardingIntroTitle(serverName, name)
        }
        return .onboardingIntroTitleNoName(serverName)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if model.steps.count > 1 {
                    Text(.onboardingIntroStepCount(model.stepIndex + 1, model.steps.count))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if model.stepIndex == 0 {
                    welcome
                }
                switch model.currentStep {
                case .playback, nil:
                    playbackStep
                case .favorites:
                    favoritesStep
                case .watchHistory:
                    watchHistoryStep
                }
            }
            // Every step starts at the leading edge, however short its text.
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(model.stepIndex)
            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .opacity))
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .animation(.snappy, value: model.stepIndex)
        // The actions stay at the bottom, where a thumb reaches them.
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if let error = model.saveError {
                    MarqueeErrorText(error)
                }
                primaryButton
                if !primaryEndsIntroduction {
                    Button {
                        Task { if await model.startWatching() { onClose(true, false) } }
                    } label: {
                        Text(.onboardingIntroStart)
                    }
                    .buttonStyle(.marquee(.glass))
                    .disabled(model.isSaving)
                }
                if model.currentStep != nil {
                    Button {
                        Task { if await model.notNow() { onClose(true, false) } }
                    } label: {
                        Text(.onboardingIntroNotNow)
                    }
                    .buttonStyle(.marquee(.plain))
                    .disabled(model.isSaving)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 8)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    /// The server name, the profile's name and the administrator's message.
    @ViewBuilder
    private var welcome: some View {
        Text(title)
            .font(.largeTitle.weight(.heavy))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        if !model.welcomeMessage.isEmpty {
            Text(verbatim: model.welcomeMessage)
                .font(.callout)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.07)))
        }
    }

    /// Start watching stands in for the step's own button on the playback
    /// step when it is the last one, and when there are no steps.
    private var primaryEndsIntroduction: Bool {
        switch model.currentStep {
        case nil: true
        case .playback: model.isLastStep
        case .favorites, .watchHistory: false
        }
    }

    /// What this profile may import from, as the web's step lists it.
    @ViewBuilder
    private var watchHistoryStep: some View {
        Label { Text(.onboardingIntroWatchHistoryTitle) } icon: { Image(systemName: "clock.arrow.circlepath") }
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)
        Text(.onboardingIntroWatchHistory)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        let names = WatchHistoryStepSources.names(history.options)
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(.onboardingIntroWatchHistorySources).font(.subheadline.weight(.semibold))
                ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                    Label { Text(name) } icon: { Image(systemName: "circle.fill").font(.system(size: 5)) }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch model.currentStep {
        case .playback where !model.isLastStep:
            Button { Task { await model.next() } } label: { Text(.firstRunTourNext) }
                .buttonStyle(.marquee(.primary, isLoading: model.isSaving))
                .disabled(model.isSaving)
        case .watchHistory:
            Button {
                showsHistoryImport = true
            } label: {
                Text(.onboardingIntroImportHistory)
            }
            .buttonStyle(.marquee(.primary))
            .disabled(model.isSaving)
        case .favorites:
            Button {
                showsPicker = true
            } label: {
                Text(.onboardingIntroPickFavorites)
            }
            .buttonStyle(.marquee(.primary, isLoading: model.isSaving))
            .disabled(model.isSaving)
        default:
            Button {
                Task { if await model.startWatching() { onClose(true, false) } }
            } label: {
                Text(.onboardingIntroStart)
            }
            .buttonStyle(.marquee(.primary, isLoading: model.isSaving))
            .disabled(model.isSaving)
        }
    }

    private typealias Keys = OnboardingIntroductionModel

    /// One row of a menu picker: the value written and its shown name.
    private struct MenuChoice: Hashable {
        let value: String
        let label: String
    }

    /// How you watch: audio language, subtitles and their language, and the
    /// skip switches the server offers. Quality is left to Settings.
    @ViewBuilder
    private var playbackStep: some View {
        Label { Text(.onboardingIntroHowYouWatch) } icon: { Image(systemName: "play.fill") }
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)
        Text(.onboardingIntroLead)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if model.spec(Keys.audioLanguageKey) != nil {
            choice(.onboardingIntroAudioLanguageLabel) {
                menuRow(.onboardingIntroAudioLanguageLabel, key: Keys.audioLanguageKey,
                        options: languageChoices(.playbackAudioLanguage,
                                                 unset: SettingPresentationMetadata.audioLanguageUnsetLabel()))
            }
        }

        if let spec = model.spec(Keys.subtitleKey) {
            choice(.onboardingIntroSubtitlesLabel) {
                menuRow(.onboardingIntroSubtitlesLabel, key: Keys.subtitleKey,
                        options: (spec.options ?? []).map { MenuChoice(value: $0.value, label: AppLanguage.string(Self.subtitleLabel($0))) })
            }
        }

        if model.showsSubtitleLanguage {
            choice(.onboardingIntroSubtitleLanguageLabel) {
                menuRow(.onboardingIntroSubtitleLanguageLabel, key: Keys.subtitleLanguageKey,
                        options: languageChoices(.playbackSubtitleLanguage,
                                                 unset: SettingPresentationMetadata.unsetLabel(
                                                    for: .playbackSubtitleLanguage, fallback: "None")))
            }
        }

        if model.offersSkips {
            choice(.onboardingIntroSkipLabel) {
                VStack(spacing: 0) {
                    if model.spec(Keys.introSkipKey) != nil {
                        skipToggle(.onboardingIntroSkipIntros, key: Keys.introSkipKey)
                    }
                    if model.spec(Keys.introSkipKey) != nil, model.spec(Keys.recapSkipKey) != nil {
                        Divider().padding(.leading, 14)
                    }
                    if model.spec(Keys.recapSkipKey) != nil {
                        skipToggle(.onboardingIntroSkipRecaps, key: Keys.recapSkipKey)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.1)))
            }
        }

        if model.anyDeviceOverride {
            Label { Text(.onboardingIntroDeviceOverride) } icon: { Image(systemName: "iphone") }
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    /// A language picker's rows: the unset choice first ("Original
    /// language", "None"), then the manifest's languages and the stored one.
    private func languageChoices(_ key: SettingKey, unset: String) -> [MenuChoice] {
        let current = model.value(key.rawValue)
        let languages = PlaybackLanguageOption.options(for: key, currentValue: current.isEmpty ? nil : current)
        return [MenuChoice(value: "", label: unset)] + languages.map { MenuChoice(value: $0.code, label: $0.label) }
    }

    /// A filled menu row, like the rest of the step, not loose menu text.
    private func menuRow(_ label: LocalizedStringResource, key: String,
                         options: [MenuChoice]) -> some View {
        let selection = Binding(get: { model.value(key) }, set: { model.setValue($0, for: key) })
        let current = options.first { $0.value == model.value(key) }?.label ?? model.value(key)
        return Menu {
            Picker(label, selection: selection) {
                ForEach(options, id: \.value) { option in
                    Text(verbatim: option.label).tag(option.value)
                }
            }
        } label: {
            HStack {
                Text(verbatim: current)
                Spacer(minLength: 8)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(verbatim: current))
        // A choice made while saving wouldn't be written.
        .disabled(model.isSaving)
    }

    private func skipToggle(_ title: LocalizedStringResource, key: String) -> some View {
        Toggle(isOn: Binding(get: { model.isOn(key) }, set: { model.setOn($0, for: key) })) {
            Text(title)
        }
        .tint(.siloSwitchOn)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .disabled(model.isSaving)
    }

    @ViewBuilder
    private var favoritesStep: some View {
        Label { Text(.onboardingIntroFavoritesTitle) } icon: { Image(systemName: "heart.fill") }
            .font(.title2.weight(.bold))
            .accessibilityAddTraits(.isHeader)
        Text(.onboardingIntroFavorites)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func choice<Control: View>(_ label: LocalizedStringResource,
                                       @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            control()
        }
    }

    /// The app's own words for the subtitle modes it knows; the server's
    /// label for one it doesn't (a stored value the sheet adds as an option).
    static func subtitleLabel(_ option: OnboardingSettingOption) -> LocalizedStringResource {
        switch option.value {
        case "auto": .onboardingIntroSubtitlesAuto
        case "always": .onboardingIntroSubtitlesAlways
        case "off": .onboardingIntroSubtitlesOff
        default: .verbatim(option.label)
        }
    }
}

/// "Finish setting up" on Home: the introduction was left unanswered, or a
/// TV left How you watch for this device to ask.
struct OnboardingFinishSetupCard: View {
    @State private var store = OnboardingFinishSetupStore.shared

    var body: some View {
        if store.isOffered {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "sparkles")
                    .font(.title3)
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(.onboardingFinishSetupTitle)
                        .font(.headline)
                    Text(.onboardingFinishSetupBody)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(.onboardingFinishSetupAction) { store.openIntroduction() }
                        .buttonStyle(.marquee(.glass, fullWidth: false, compact: true))
                        .padding(.top, 4)
                }
                Spacer(minLength: 0)
                Button {
                    Task { await store.dismiss() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(.onboardingFinishSetupDismiss))
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .transition(.opacity)
        }
    }
}

/// Settings → Getting started: the introduction again, and the screens
/// behind its choices.
struct GettingStartedSettingsView: View {
    let onOpenPlayback: () -> Void
    /// The Mac also brings the main window forward, where the sheet opens.
    var onOpenIntroduction: (() -> Void)? = nil
    @State private var store = OnboardingFinishSetupStore.shared
    @State private var showsPicker = false
    @State private var showsHistoryImport = false

    var body: some View {
        TheatreGlassScrollPage {
            TheatreGlassSection {
                TheatreGlassActionRow(
                    title: store.isOffered ? .onboardingGettingStartedResume : .onboardingGettingStartedReplay,
                    subtitle: .onboardingGettingStartedIntroCaption,
                    systemImage: "sparkles",
                    showsChevron: true
                ) {
                    store.openIntroduction()
                    onOpenIntroduction?()
                }
            }
            TheatreGlassSection {
                TheatreGlassActionRow(title: .onboardingGettingStartedPlayback,
                                      subtitle: .onboardingGettingStartedPlaybackCaption,
                                      systemImage: "play.fill", showsChevron: true, action: onOpenPlayback)
                TheatreGlassDivider(inset: 54)
                TheatreGlassActionRow(title: .onboardingGettingStartedWatchHistory,
                                      subtitle: .onboardingGettingStartedWatchHistoryCaption,
                                      systemImage: "clock.arrow.circlepath", showsChevron: true) {
                    showsHistoryImport = true
                }
                TheatreGlassDivider(inset: 54)
                TheatreGlassActionRow(title: .onboardingGettingStartedFavorites,
                                      subtitle: .onboardingGettingStartedFavoritesCaption,
                                      systemImage: "heart.fill", showsChevron: true) { showsPicker = true }
            }
        }
        .settingsPage(title: .onboardingGettingStartedTitle)
        .sheet(isPresented: $showsPicker) {
            NavigationStack {
                FavoritesPickerView { _ in showsPicker = false } onSkip: { showsPicker = false }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { showsPicker = false } label: { Label(.commonDone, systemImage: "xmark") }
                                .labelStyle(.iconOnly)
                        }
                    }
            }
        }
        .sheet(isPresented: $showsHistoryImport) {
            NavigationStack {
                WatchHistoryImportView { _ in showsHistoryImport = false }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button { showsHistoryImport = false } label: { Label(.commonDone, systemImage: "xmark") }
                                .labelStyle(.iconOnly)
                        }
                    }
            }
        }
    }
}
#endif
