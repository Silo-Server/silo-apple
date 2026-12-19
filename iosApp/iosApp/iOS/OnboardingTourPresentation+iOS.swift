import SwiftUI

#if os(iOS)
private struct OnboardingTourGateModifier: ViewModifier {
    var router: AppRouter
    @State private var model = OnboardingTourGateModel()
    @State private var finishSetup = OnboardingFinishSetupStore.shared
    @Environment(\.isStartupSplashVisible) private var isStartupSplashVisible

    func body(content: Content) -> some View {
        content
            // Profile IDs repeat across accounts, so the account is part of the id.
            .task(id: "\(AccountScope.current?.localAccountId ?? "")|\(AuthService.shared.profileId ?? "")") {
                await model.check(profileId: AuthService.shared.profileId)
            }
            .fullScreenCover(isPresented: Binding(
                // The tour opens once the startup splash has lifted.
                get: { model.showTour && !isStartupSplashVisible },
                set: { model.showTour = $0 }
            )) {
                NavigationStack {
                    OnboardingTourView(
                        router: router,
                        resumeStepId: model.resumeStepId,
                        onDismiss: model.dismiss
                    )
                }
            }
            // The compact introduction: on first sign-in for a new profile,
            // or reopened from Finish setting up or Getting started.
            .sheet(isPresented: Binding(
                get: { (model.showIntroduction || finishSetup.requestsIntroduction) && !isStartupSplashVisible },
                set: { if !$0 { closeIntroduction(answered: false, openForYou: false) } }
            )) {
                OnboardingIntroductionView(marksShown: model.showIntroduction) { answered, openForYou in
                    closeIntroduction(answered: answered, openForYou: openForYou)
                }
            }
    }

    private func closeIntroduction(answered: Bool, openForYou: Bool) {
        let firstShow = model.showIntroduction
        finishSetup.requestsIntroduction = false
        if firstShow { model.introductionClosed(finished: answered) }
        if answered { finishSetup.answered() }
        if openForYou {
            // Apple has no standalone favorites picker; For You stands in.
            router.popToRoot()
            router.switchTab(to: .recommendations)
        }
    }
}

extension View {
    func onboardingTourGate(router: AppRouter) -> some View {
        modifier(OnboardingTourGateModifier(router: router))
    }

    func onboardingPageStyle() -> some View {
        tabViewStyle(.page(indexDisplayMode: .never))
    }
}
#endif
