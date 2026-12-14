import SwiftUI

/// The screen tree for each auth state, and the routes the signed-out and
/// profile-picker stacks push. The signed-in shells are `MainTabView` and
/// `TVMainTabView`.
extension ContentView {
    @ViewBuilder
    var authContent: some View {
        switch router.authState {
        case .loading:
            // Covered by the startup splash until the stored route resolves.
            Color.siloBackground.ignoresSafeArea()

        case .needsServerSetup:
            #if os(tvOS)
            TVServerSetupView(router: router)
            #elseif os(iOS)
            NavigationStack {
                ServerSetupView(router: router)
            }
            #else
            ServerSetupView(router: router)
            #endif

        case .needsLogin:
            NavigationStack(path: $router.path) {
                loginRoot
                    .navigationDestination(for: Route.self) { route in
                        destinationView(for: route)
                    }
            }

        case .serverRecovery(let reason):
            NavigationStack(path: $router.path) {
                RestoredServerRecoveryView(
                    router: router,
                    reason: reason,
                    coordinator: serverRecoveryCoordinator
                )
                    .navigationDestination(for: Route.self) { route in
                        profileFlowDestination(for: route)
                    }
            }
            .environment(router)

        case .needsPasswordChange:
            #if os(tvOS)
            // Apple TV never hands off to the password change
            // (`ProfileSelectionViewModel.handsOffToPasswordChange`); its picker
            // shows the error instead.
            profileSelection
            #elseif os(iOS)
            NavigationStack {
                PasswordChangeView(router: router)
            }
            #else
            PasswordChangeView(router: router)
            #endif

        case .needsProfile:
            profileSelection

        case .authenticated:
            #if os(tvOS)
            TVMainTabView(router: router)
                .onboardingTourGate(router: router)
            #else
            MainTabView(router: router)
                .onboardingTourGate(router: router)
            #endif
        }
    }

    var profileSelection: some View {
        NavigationStack(path: $router.path) {
            profileFlowRoot
                .navigationDestination(for: Route.self) { route in
                    profileFlowDestination(for: route)
                }
        }
        .environment(router)
    }

    /// The open account's "Who's watching?", or Change Account while no
    /// account is open and another can be chosen (spec §4.1), or while the
    /// person chooses the account first (spec §4.2).
    @ViewBuilder
    var profileFlowRoot: some View {
        if router.authState == .needsProfile, router.showsChangeAccountRoot {
            #if os(tvOS)
            TVChangeAccountView()
            #else
            ChangeAccountView()
            #endif
        } else {
            ProfileSelectionView(router: router)
                .id(router.profileFlowRevision)
        }
    }

    @ViewBuilder
    var loginRoot: some View {
        #if os(tvOS)
        if let renewal = router.accountSignIn?.pairedRenewal {
            SyncTVView(requiredServer: renewal.owner.server, renewal: renewal) { _ in
                router.showProfileSelection()
            }
        } else {
            TVLoginView(router: router)
        }
        #elseif os(iOS)
        if let renewal = router.accountSignIn?.pairedRenewal {
            SyncTabletReceiver(renewal: renewal, renewalRouter: router)
        } else {
            LoginView(router: router)
        }
        #else
        LoginView(router: router)
        #endif
    }

    @ViewBuilder
    func destinationView(for route: Route) -> some View {
        switch route {
        case .serverNeedsSetup, .serverSetup:
            serverSetupDestination(for: route)
        default:
            // Signed-out screens push only the routes above, and every
            // auth-state change clears `router.path` first, so reaching this
            // is a bug.
            let _ = assertionFailure("No signed-out destination for \(route)")
            UnknownRouteView()
        }
    }

    /// Destinations reachable from the profile-selection stack. The
    /// "Change Server" chip pushes `.serverList`; from there the user
    /// can swap active servers or dive into `.serverSetup` to add a
    /// new one. Auth-flow routes are included so an "Add Server" tap
    /// on tvOS — which stays inside this stack rather than flipping
    /// `authState` — still lands on a real view.
    @ViewBuilder
    func profileFlowDestination(for route: Route) -> some View {
        switch route {
        case .serverList, .accounts, .changeAccount:
            RouteDestinationView(route) { UnknownRouteView() }
        case .serverSetup, .serverNeedsSetup:
            serverSetupDestination(for: route)
        default:
            UnknownRouteView()
        }
    }

    @ViewBuilder
    func serverSetupDestination(for route: Route) -> some View {
        if case .serverNeedsSetup = route {
            #if os(tvOS)
            TVServerNeedsSetupView(router: router)
            #else
            ServerNeedsSetupView(router: router)
            #endif
        } else {
            #if os(tvOS)
            TVServerSetupView(router: router)
            #else
            ServerSetupView(router: router)
            #endif
        }
    }
}
