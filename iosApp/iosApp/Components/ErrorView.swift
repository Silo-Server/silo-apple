import SwiftUI

/// Error screen with status-aware copy and recovery buttons.
///
/// `onGoBack` and `onSignOut` fall back to the ambient `AppRouter`, so call
/// sites normally only supply `onRetry`. `onGoBack` auto-hides at the root
/// of the navigation stack; inside an open detail card it steps back in the
/// card, or closes the card from its first page. Pass an explicit closure to
/// override either.
///
/// When the server comes back after an outage that caused the error, the page
/// on screen runs `onRetry` by itself (`RetryAfterOutage`).
struct ErrorView: View {
    @Environment(\.locale) private var locale
    let state: ErrorState
    var onRetry: (() -> Void)? = nil
    var onGoBack: (() -> Void)? = nil
    var onSignOut: (() -> Void)? = nil
    var onManageServers: (() -> Void)? = nil
    /// False where a retry does more than load a page, such as start sound.
    var retriesAfterOutage = true
    /// A page that also hears about recovery outside its error view can
    /// coordinate those automatic loads without changing the Retry button.
    var onRetryAfterOutage: (() -> Void)? = nil
    #if os(tvOS)
    /// For an `onRetry` that also moves focus from the button it removes: what
    /// the page runs by itself while focus is somewhere else.
    var onRetryInPlace: (() -> Void)? = nil
    /// Incremented by a parent shell when handing focus down into this error
    /// state so the primary recovery button claims focus cleanly.
    var primaryFocusRequest: Int = 0
    /// Called only when the user presses Up from the primary (top) button,
    /// leaving native vertical navigation intact between secondary buttons.
    var onMoveUpFromPrimary: (() -> Void)? = nil
    @FocusState private var isPrimaryFocused: Bool
    /// Hit testing alone leaves these buttons focusable behind an open
    /// top-bar menu, so they would keep focus from it.
    @Environment(\.isTVPageBehindMenu) private var isBehindMenu
    #endif

    @Environment(AppRouter.self) private var router

    var body: some View {
        page.modifier(RetryAfterOutage(isWanted: retriesAfterOutage && state.endsWithOutage, retry: retryAfterOutage))
    }

    private var retryAfterOutage: (() -> Void)? {
        if let onRetryAfterOutage { return onRetryAfterOutage }
        #if os(tvOS)
        if let onRetryInPlace { return { isPrimaryFocused ? onRetry?() : onRetryInPlace() } }
        #endif
        return onRetry
    }

    @ViewBuilder
    private var page: some View {
        #if os(tvOS)
        VStack(spacing: SiloTheme.padding) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 72))
                .foregroundStyle(Color.siloError)

            Text(Self.headlineResource(for: state))
                .font(.siloHeadline)
                .foregroundStyle(Color.siloOnSurface)
                .multilineTextAlignment(.center)

            Text(state.message)
                .font(.siloBody)
                .foregroundStyle(Color.siloSecondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, SiloTheme.largePadding)

            actionCluster
                .disabled(isBehindMenu)
                .padding(.top, SiloTheme.smallPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        ContentUnavailableView {
            Label {
                Text(Self.headlineResource(for: state))
                    .foregroundStyle(Color.siloOnSurface)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.siloError)
            }
        } description: {
            Text(state.message)
                .foregroundStyle(Color.siloSecondaryText)
        } actions: {
            actionCluster
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    private var actionCluster: some View {
        VStack(spacing: SiloTheme.smallPadding) {
            if let primary = primaryAction {
                Button(primary.title, action: primary.run)
                    .siloPrimaryButton()
                    #if os(tvOS)
                    .fixedSize()
                    .focused($isPrimaryFocused)
                    .onMoveCommand { direction in
                        if direction == .up { onMoveUpFromPrimary?() }
                    }
                    .onChange(of: primaryFocusRequest, initial: true) { _, request in
                        guard request > 0 else { return }
                        isPrimaryFocused = true
                    }
                    #else
                    .frame(minWidth: 200)
                    #endif
            }
            ForEach(Array(secondaryActions.enumerated()), id: \.offset) { _, action in
                Button(action.title, action: action.run)
                    #if os(tvOS)
                    .buttonStyle(.siloFlat)
                    #else
                    .buttonStyle(.plain)
                    #endif
                    .foregroundStyle(Color.siloSecondaryText)
                    .font(.siloBody)
                    .padding(.top, 4)
            }
        }
    }

    nonisolated static func headline(for state: ErrorState) -> String {
        AppLanguage.string(headlineResource(for: state))
    }

    nonisolated static func headlineResource(for state: ErrorState) -> LocalizedStringResource {
        if state.updateRequirement != nil { return .shellErrorViewUpdateRequired }
        if state.isAuthFailure { return .shellErrorViewSessionExpired }
        if state.isForbidden { return .shellErrorViewNotAllowed }
        if state.isNotFound { return .shellErrorViewNotFound }
        return .statusErrorGeneric
    }

    // MARK: - Action selection

    enum Recovery: Equatable { case signInAgain, goBack, tryAgain }

    struct RecoveryPlan: Equatable {
        let primary: Recovery?
        let secondary: [Recovery]
    }

    /// Which recovery actions a state offers. Only a 401 offers sign-in; a
    /// 403 or 404 prefers leaving the screen, since retrying rarely helps.
    nonisolated static func recoveryPlan(for state: ErrorState, canRetry: Bool, canGoBack: Bool) -> RecoveryPlan {
        if state.isAuthFailure {
            return RecoveryPlan(primary: .signInAgain, secondary: canRetry ? [.tryAgain] : [])
        }
        if state.isNotFound || state.isForbidden, canGoBack {
            return RecoveryPlan(primary: .goBack, secondary: canRetry ? [.tryAgain] : [])
        }
        if canRetry { return RecoveryPlan(primary: .tryAgain, secondary: []) }
        if canGoBack { return RecoveryPlan(primary: .goBack, secondary: []) }
        return RecoveryPlan(primary: nil, secondary: [])
    }

    private struct Action {
        let title: LocalizedStringResource
        let run: () -> Void
    }

    /// Inside an open detail card, Back steps out of a page pushed in the
    /// card, and on the card's own page it closes the card. It never touches
    /// the stack behind the card.
    private var resolvedOnGoBack: (() -> Void)? {
        if let onGoBack { return onGoBack }
        #if os(iOS)
        if router.presentedItemDetail != nil {
            return router.itemDetailPath.isEmpty
                ? { router.dismissItemDetail() }
                : { router.goBackInItemDetail() }
        }
        #endif
        return router.path.isEmpty ? nil : { router.goBack() }
    }

    private var resolvedOnSignOut: () -> Void {
        onSignOut ?? { router.signOutAfterSessionExpired() }
    }

    private var plan: RecoveryPlan {
        Self.recoveryPlan(for: state, canRetry: onRetry != nil, canGoBack: resolvedOnGoBack != nil)
    }

    private var primaryAction: Action? {
        plan.primary.flatMap(action(for:))
    }

    private var secondaryActions: [Action] {
        var actions: [Action] = []
        if let onManageServers {
            actions.append(Action(title: .shellErrorViewManageServers, run: onManageServers))
        }
        actions.append(contentsOf: plan.secondary.compactMap(action(for:)))
        return actions
    }

    private func action(for recovery: Recovery) -> Action? {
        switch recovery {
        case .signInAgain:
            return Action(title: .settingsAccountsSignInAgain, run: resolvedOnSignOut)
        case .goBack:
            return resolvedOnGoBack.map { Action(title: .playerGoBack, run: $0) }
        case .tryAgain:
            return onRetry.map { Action(title: .shellErrorViewTryAgain, run: $0) }
        }
    }
}
