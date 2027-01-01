import SwiftUI

#if !os(tvOS)
/// Server-driven first-run feature tour. The manifest comes from
/// /onboarding/flow (already filtered per server and profile); this view
/// renders the step kinds it knows and skips the rest — that skip is the
/// forward-compatibility contract. Progress and completion post per profile,
/// so finishing here silences the web and Android too.
struct OnboardingTourView: View {
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    #endif
    var router: AppRouter
    var resumeStepId: String? = nil
    let onDismiss: () -> Void
    @State private var viewModel = OnboardingTourViewModel()

    var body: some View {
        content
            .navigationBarBackButtonHidden()
            #if os(iOS)
            .toolbar {
                if !viewModel.isLoading, !viewModel.steps.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await viewModel.skip() }
                        } label: {
                            if verticalToolbarEdge != nil {
                                Label(.firstRunTourSkip, systemImage: "xmark")
                            } else {
                                Text(.firstRunTourSkip)
                            }
                        }
                        .disabled(viewModel.isSaving)
                    }
                }
            }
            .marqueeTransparentNavigation(showsNavigationBar: true)
            #endif
            .task { await viewModel.load(resumeStepId: resumeStepId) }
            .subtitleLanguagePrompt(
                isPresented: Binding(
                    get: { viewModel.stepAwaitingLanguage != nil },
                    set: { if !$0 { viewModel.stepAwaitingLanguage = nil } }
                ),
                languages: PlaybackLanguageOption.all
            ) { [step = viewModel.stepAwaitingLanguage] language in
                guard let step else { return }
                Task { await viewModel.chooseAlwaysOn(step: step, language: language) }
            }
            .onChange(of: viewModel.finished) { _, finished in
                guard finished else { return }
                onDismiss()
                apply(route: viewModel.completionRoute)
            }
    }

    @ViewBuilder
    private var content: some View {
        #if os(macOS)
        OnboardingTourMacLayout(viewModel: viewModel) { route in
            Task { await viewModel.finish(route: route) }
        }
        #else
        ZStack {
            MarqueeBackdrop()
            MarqueeScrim(style: .ambient)
            Group {
                if viewModel.isLoading || viewModel.steps.isEmpty {
                    ProgressView()
                        .tint(Color.siloOnSurface)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    tourBody
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .marqueeDisplayCentered(maxContentWidth: 440, horizontalPadding: 0)
        }
        #endif
    }

    // MARK: Phone and iPad layout (the Mac's is OnboardingTourMacLayout)

    #if !os(macOS)
    @ViewBuilder
    private var tourBody: some View {
        let step = viewModel.steps[viewModel.currentIndex]
        let isLast = viewModel.currentIndex == viewModel.steps.count - 1

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 6) {
                    ForEach(viewModel.steps.indices, id: \.self) { index in
                        Capsule()
                            .fill(index == viewModel.currentIndex
                                ? Color.siloOnSurface
                                : Color.siloOnSurface.opacity(0.25))
                            .frame(width: index == viewModel.currentIndex ? 18 : 6, height: 6)
                    }
                }
                Spacer()
            }

            TabView(selection: .constant(viewModel.currentIndex)) {
                ForEach(viewModel.steps.indices, id: \.self) { index in
                    stepContent(viewModel.steps[index])
                        .tag(index)
                }
            }
            .onboardingPageStyle()

            if let error = viewModel.error {
                VStack(alignment: .leading, spacing: 8) {
                    MarqueeErrorText(error)
                    Button(.firstRunTourContinueWithoutSaving) {
                        Task { await viewModel.continueWithoutSaving() }
                    }
                    .buttonStyle(.marquee(.glass, fullWidth: false))
                    .disabled(viewModel.isSaving)
                }
                .padding(.bottom, 12)
            }

            HStack(spacing: 10) {
                if viewModel.currentIndex > 0 {
                    Button(.commonBack) { viewModel.back() }
                        .buttonStyle(.marquee(.glass, fullWidth: false))
                        .disabled(viewModel.isSaving)
                }
                Button {
                    Task {
                        if step.kind == "handoff" || isLast {
                            await viewModel.finish()
                        } else {
                            await viewModel.advance()
                        }
                    }
                } label: {
                    Text(viewModel.isSaving
                        ? LocalizedStringResource.firstRunTourSaving
                        : step.kind == "handoff" || isLast ? .commonDone
                        : viewModel.currentIndex == 0 ? .firstRunTourShowMe : .firstRunTourNext)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.marquee(.primary, isLoading: viewModel.isSaving))
                .disabled(viewModel.isSaving)
            }
        }
    }

    private func stepContent(_ step: OnboardingStep) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Image(systemName: Self.illustrationSymbol(step.illustration))
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Color.siloOnSurface)
                .frame(width: 56, height: 56)
                .background(Color.siloOnSurface.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
                .padding(.bottom, 20)
                .accessibilityHidden(true)

            if let title = step.title {
                Text(title)
                    .font(.siloTitle)
                    .foregroundStyle(Color.siloOnSurface)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let body = step.body {
                Text(body)
                    .font(.siloBody)
                    .foregroundStyle(Color.siloSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }

            if step.kind == "setting_choice", let spec = step.setting {
                settingChoice(step: step, spec: spec)
                    .padding(.top, 22)
            }

            if step.kind == "feature_card",
               let label = step.actionLabel,
               let route = step.route,
               Self.supportedRoutes.contains(route) {
                Button(label) {
                    Task { await viewModel.finish(route: route) }
                }
                .buttonStyle(.marquee(.glass, fullWidth: false))
                .disabled(viewModel.isSaving)
                .padding(.top, 18)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func settingChoice(step: OnboardingStep, spec: OnboardingSettingSpec) -> some View {
        if spec.control == "toggle" {
            Toggle(
                spec.label ?? step.title ?? AppLanguage.string(.firstRunTourEnabled),
                isOn: Binding(
                    get: { viewModel.isToggleEnabled(for: step) },
                    set: { enabled in
                        Task {
                            await viewModel.choose(
                                step: step,
                                value: enabled ? "true" : "false"
                            )
                        }
                    }
                )
            )
            .font(.siloBody)
            .foregroundStyle(Color.siloOnSurface)
            // The accent is near-white, which would hide an on switch's knob.
            .tint(.siloSwitchOn)
            .disabled(viewModel.isSaving)
            .padding(14)
            .siloGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: Color.siloSurfaceVariant.opacity(0.65))
        } else {
            optionSettingChoice(step: step, spec: spec)
        }
    }

    private func optionSettingChoice(step: OnboardingStep, spec: OnboardingSettingSpec) -> some View {
        VStack(spacing: 4) {
            ForEach(spec.options ?? [], id: \.value) { option in
                let isSelected = viewModel.selectedValues[step.id] == option.value
                    || (viewModel.selectedValues[step.id] == nil && option.value == spec.default)
                Button {
                    Task { await viewModel.choose(step: step, value: option.value) }
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .strokeBorder(
                                isSelected ? Color.siloOnSurface : Color.siloOnSurface.opacity(0.4),
                                lineWidth: 1.5
                            )
                            .background(Circle().fill(isSelected ? Color.siloOnSurface : .clear).padding(3))
                            .frame(width: 16, height: 16)
                        Text(option.label)
                            .font(.siloBody.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(Color.siloOnSurface)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        isSelected ? Color.siloOnSurface.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isSaving)
            }
        }
        .padding(10)
        .siloGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: Color.siloSurfaceVariant.opacity(0.65))
    }
    #endif

    /// Client-side illustration keys — the server only ever names them.
    static func illustrationSymbol(_ key: String?) -> String {
        switch key {
        case "watchlist": return "heart.fill"
        case "watch-together": return "person.2.fill"
        case "calendar": return "calendar"
        case "playback": return "play.circle.fill"
        case "subtitles": return "captions.bubble.fill"
        case "requests": return "wand.and.stars"
        default: return "sparkles"
        }
    }

    static let supportedRoutes: Set<String> = [
        "/calendar",
        "/requests",
        "/taste-seed",
    ]

    /// Server routes are data, never arbitrary navigation instructions. Keep
    /// this allowlist small and fall back to Home for unknown/future routes.
    private func apply(route: String?) {
        router.popToRoot()
        switch route {
        case "/calendar":
            router.switchTab(to: .calendar)
        case "/requests":
            router.navigate(to: .requestsHub)
        case "/taste-seed":
            // Apple has no standalone seed picker; For You is the native
            // recommendations destination backed by the same preferences.
            router.switchTab(to: .recommendations)
        default:
            router.switchTab(to: .home)
        }
    }
}
#endif
