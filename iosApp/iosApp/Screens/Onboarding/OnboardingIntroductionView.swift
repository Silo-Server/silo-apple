import SwiftUI

#if !os(tvOS)
/// The compact introduction on iPhone, iPad and Mac: the welcome, the
/// quality limit and subtitle mode prefilled with real values, and Pick
/// favorites when the server offers it, on one screen. It replaces the
/// multi-step tour on servers with `compact_flow`.
struct OnboardingIntroductionView: View {
    @State private var model: OnboardingIntroductionModel
    /// `answered` is true after Start watching or Skip went through;
    /// `openForYou` after Pick favorites.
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
            .toolbar {
                // An acknowledgment the administrator requires can't be closed.
                if !model.requireAck {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { onClose(false, false) } label: {
                            Label(.commonDone, systemImage: "xmark")
                        }
                        .labelStyle(.iconOnly)
                        .disabled(model.isSaving)
                    }
                }
            }
        }
        .task { await model.load() }
        // Another device finished first: nothing was saved here.
        .onChange(of: model.phase) { _, phase in
            if phase == .finishedElsewhere { onClose(true, false) }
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
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.largeTitle.weight(.heavy))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(.onboardingIntroLead)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !model.welcomeMessage.isEmpty {
                    Text(verbatim: model.welcomeMessage)
                        .font(.callout)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.07)))
                }

                if let spec = model.qualitySpec {
                    choice(.onboardingIntroQualityLabel) {
                        Picker(.onboardingIntroQualityLabel, selection: $model.quality) {
                            ForEach(spec.options ?? [], id: \.value) { option in
                                Text(Self.qualityLabel(option)).tag(option.value)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }

                if let spec = model.subtitleSpec {
                    choice(.onboardingIntroSubtitlesLabel) {
                        // A filled row like the segmented control above, not loose menu text.
                        Menu {
                            Picker(.onboardingIntroSubtitlesLabel, selection: $model.subtitleMode) {
                                ForEach(spec.options ?? [], id: \.value) { option in
                                    Text(Self.subtitleLabel(option)).tag(option.value)
                                }
                            }
                        } label: {
                            HStack {
                                Text(Self.subtitleLabel(spec.options?.first { $0.value == model.subtitleMode }
                                    ?? OnboardingSettingOption(value: model.subtitleMode, label: model.subtitleMode)))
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
                        .accessibilityLabel(Text(.onboardingIntroSubtitlesLabel))
                        .accessibilityValue(Text(Self.subtitleLabel(spec.options?.first { $0.value == model.subtitleMode }
                            ?? OnboardingSettingOption(value: model.subtitleMode, label: model.subtitleMode))))
                    }
                }

                if model.anyDeviceOverride {
                    Label { Text(.onboardingIntroDeviceOverride) } icon: { Image(systemName: "iphone") }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if model.offersFavorites {
                    Text(.onboardingIntroFavorites)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        // The actions stay at the bottom, where a thumb reaches them.
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if let error = model.saveError {
                    MarqueeErrorText(error)
                }
                Button {
                    Task { if await model.startWatching() { onClose(true, false) } }
                } label: {
                    Text(.onboardingIntroStart)
                }
                .buttonStyle(.marquee(.primary, isLoading: model.isSaving))
                .disabled(model.isSaving)

                if model.offersFavorites {
                    Button {
                        Task { if await model.startWatching() { onClose(true, true) } }
                    } label: {
                        Text(.onboardingIntroPickFavorites)
                    }
                    .buttonStyle(.marquee(.glass))
                    .disabled(model.isSaving)
                }

                if !model.requireAck {
                    Button {
                        Task { if await model.skip() { onClose(true, false) } }
                    } label: {
                        Text(.onboardingIntroSkip)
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

    private func choice<Control: View>(_ label: LocalizedStringResource,
                                       @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            control()
        }
    }

    /// The app's own words for the values it knows; the server's label
    /// for one it doesn't (a stored value the sheet adds as an option).
    static func qualityLabel(_ option: OnboardingSettingOption) -> LocalizedStringResource {
        switch option.value {
        case "auto": .onboardingIntroQualityAuto
        case "2160p": .onboardingIntroQuality4K
        case "original": .onboardingIntroQualityOriginal
        default: .verbatim(option.label)
        }
    }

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
/// TV left the quality and subtitles for this device to ask.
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
    let onOpenForYou: () -> Void
    /// The Mac also brings the main window forward, where the sheet opens.
    var onOpenIntroduction: (() -> Void)? = nil
    @State private var store = OnboardingFinishSetupStore.shared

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
                TheatreGlassActionRow(title: .onboardingGettingStartedFavorites,
                                      subtitle: .onboardingGettingStartedFavoritesCaption,
                                      systemImage: "heart.fill", showsChevron: true, action: onOpenForYou)
            }
        }
        .settingsPage(title: .onboardingGettingStartedTitle)
    }
}
#endif
