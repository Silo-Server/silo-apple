import SwiftUI

#if !os(tvOS)
/// Sign-in on iPhone, iPad and Mac: the server's browser providers from
/// discovery and, when the server takes passwords, username and password.
/// iOS/macOS only — tvOS uses `TVLoginView`, which leads with device sign-in.
/// `LoginViewModel` owns the sign-in rules; this view lays them out.
struct LoginView: View {
    var router: AppRouter
    @State private var viewModel = LoginViewModel()
    @State private var server = SignInServerModel()
    @State private var choosesProviderForAccountSwitch = false
    /// Several providers fold the password form behind a button until asked.
    @State private var expandsPasswordForm = false
    /// Counts failed password attempts so the fields shake on each one.
    @State private var passwordFailures = 0
    @State private var showsForgotPassword = false
    /// One-tap sign-in with a setup code from the computer (D1).
    @State private var setupCode = SetupCodeSignInModel()
    @State private var showsCodeScanner = false
    @State private var scannedCode: SetupInput?
    /// Discovery has answered, so browser sign-in may start by itself.
    @State private var optionsLoaded = false
    @State private var isShowing = false
    @FocusState private var focusedField: Field?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    #if os(iOS)
    @Environment(\.siloVerticalToolbarEdge) private var verticalToolbarEdge
    #endif

    private enum Field: Hashable { case username, password }

    var body: some View {
        // Leaving mid-sign-in would let the finished sign-in pull the app
        // back from server setup, so going back waits until it settles.
        stage
        .onAppear {
            // Before discovery can show the fields or start browser sign-in:
            // a code brought here is checked first.
            setupCode.claim(serverURL: server.serverURL)
            viewModel.setupLinkID = setupCode.linkID
                ?? SetupLinkRouting.shared.followedLink(on: server.serverURL)?.id
            isShowing = true
        }
        .onDisappear { isShowing = false }
        .task {
            MarqueeScene.shared.focus = .account
            MarqueeScene.shared.personalTint = nil
            // An account signing in again starts with its username.
            if viewModel.username.isEmpty, let prefill = router.signInPrefill {
                viewModel.username = prefill
            }
            await server.load()
        }
        // The code is for an account already signed in here: switch to it,
        // leave the code unused, and say so without stopping anything.
        .onChange(of: setupCode.state) { _, state in
            switch state {
            case .refused, .wrongServer:
                // The code can't sign in: its link is done with.
                SetupLinkRouting.finish(setupCode.linkID)
            default:
                break
            }
            guard case .alreadySignedIn(let name, let accountId, let serverId) = state else { return }
            let linkID = setupCode.linkID
            Task {
                do {
                    // The code stays set aside until the account opens.
                    guard try await router.openAccount(accountId, onServer: serverId) else {
                        // Its session was refused on the way: the code is
                        // still good for it, so Continue comes back.
                        setupCode.switchDidNotOpen()
                        await reloadSetupCodeIfStillShowing()
                        return
                    }
                    setupCode.switchOpened()
                    SetupLinkRouting.finish(linkID)
                    router.showNotice(AppLanguage.string(.signInSetupCodeAlreadySignedIn(name)))
                } catch {
                    setupCode.switchDidNotOpen()
                    router.accountActionError = error.localizedDescription
                    await reloadSetupCodeIfStillShowing()
                }
            }
        }
        .task {
            // Fetches the identity when it isn't known yet, so the check
            // against the capability's server_id always runs.
            let serverId = await AuthService.shared.verifiedIdentityOfActiveServer()
            await setupCode.load(serverURL: server.serverURL, serverId: serverId)
        }
        .task {
            await viewModel.loadSignInOptions()
            optionsLoaded = true
        }
        // Browser sign-in starts by itself only once discovery has answered
        // and no setup code is being checked or offered.
        .task(id: [optionsLoaded, setupCode.holdsBackAutoStart]) {
            guard optionsLoaded, !setupCode.holdsBackAutoStart else { return }
            await viewModel.startRequestedSignIn(router: router)
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from Settings or another app: read discovery again without
            // blanking the screen, so a failed first read recovers by itself.
            guard phase == .active, !isBusy, viewModel.discovery != .loading else { return }
            Task { await viewModel.loadSignInOptions(showsLoading: false) }
        }
        .confirmationDialog(.signInDifferentAccount, isPresented: $choosesProviderForAccountSwitch,
                            titleVisibility: .visible) {
            ForEach(viewModel.browserProviders, id: \.id) { provider in
                Button(SignInOptions.buttonTitle(for: provider)) { signIn(with: provider, choosingAccount: true) }
            }
            Button(.commonCancel, role: .cancel) {}
        }
        .navigationDestination(isPresented: $showsForgotPassword) {
            ForgotPasswordView(login: viewModel.username)
        }
        #if os(iOS)
        .sheet(isPresented: $showsCodeScanner, onDismiss: {
            guard case .server(let address, let code?) = scannedCode else { return }
            scannedCode = nil
            Task {
                await setupCode.scanned(code: code, server: address, currentServerURL: server.serverURL)
            }
        }) {
            SetupCodeScannerSheet { scannedCode = $0 }
        }
        #endif
    }

    @ViewBuilder
    private var stage: some View {
        #if os(iOS)
        MarqueeStage(scrim: .bottomDeep, frostStart: 0.40, onBack: isBusy ? nil : { leave() }) {
            signInContent
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: leave) {
                    Label(backLabel, systemImage: "chevron.backward")
                }
                .disabled(isBusy)
                .accessibilityLabel(backLabel)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if verticalToolbarEdge != nil {
                    verticalServerMenu
                } else {
                    serverMenu
                }
            }
            .siloHiddenToolbarBackgroundIfHorizontal(verticalToolbarEdge == nil)
        }
        .marqueeTransparentNavigation(showsNavigationBar: true)
        #else
        MarqueeStage(scrim: .bottomDeep, frostStart: 0.40, onBack: isBusy ? nil : { leave() }) {
            MarqueeTopBar {
                MarqueeIconButton(systemImage: "chevron.backward",
                                  accessibilityLabel: backLabel) {
                    leave()
                }
                .disabled(isBusy)
            } trailing: {
                serverMenu
            }
        } content: {
            signInContent
        }
        .marqueeTransparentNavigation()
        #endif
    }

    @ViewBuilder
    private var signInContent: some View {
        MarqueeHeadline(
            title: AppLanguage.string(.signInTitle),
            // An expired session says why sign-in is back on screen.
            lead: router.loginNotice?.message(serverName: server.serverName)
                ?? addingLead
                ?? server.branding?.loginSubtitle ?? AppLanguage.string(.signInLead(server.serverName))
        )
        options
            .padding(.top, 24)
            .animation(.easeInOut(duration: 0.2), value: viewModel.error)
            .animation(.easeInOut(duration: 0.2), value: viewModel.networkSignInError)
            .animation(.easeInOut(duration: 0.2), value: viewModel.discovery)
            .sensoryFeedback(.error, trigger: viewModel.error) { _, error in error != nil }
            .sensoryFeedback(.error, trigger: viewModel.networkSignInError) { _, error in error != nil }
    }

    static var noSignInText: String { AppLanguage.string(.signInErrorNoUsableMethod) }

    /// Back to the picker while another saved account can be chosen, else to
    /// Change Account while other accounts or servers are saved; otherwise to
    /// server setup, as on a first sign-in (`AppRouter.leaveSignIn`).
    private func leave() {
        SetupLinkRouting.abandon()
        router.leaveSignIn()
    }

    /// After a switch that didn't open the code's account: if this screen
    /// is still the one showing, it offers the code again. A sign-in screen
    /// the switch routed to picks it up itself.
    private func reloadSetupCodeIfStillShowing() async {
        try? await Task.sleep(for: .milliseconds(300))
        guard isShowing, PendingSetupCode.shared.holds(server: server.serverURL) else { return }
        let serverId = await AuthService.shared.verifiedIdentityOfActiveServer()
        await setupCode.load(serverURL: server.serverURL, serverId: serverId)
    }

    private var backLabel: String {
        if router.canReturnToPicker { return AppLanguage.string(.commonBack) }
        return AppLanguage.string(router.signInLeavesForChangeAccount ? LocalizedStringResource.signInChangeAccount : .commonChangeServer)
    }

    /// Adding an account beside the ones already saved on this server.
    private var addingLead: String? {
        guard let request = router.accountSignIn, request.renewingAccountId == nil else { return nil }
        return AppLanguage.string(.signInAddingLead(server.serverName))
    }

    private var serverOptions: some View {
        Section(server.hostLabel) {
            Button {
                // Leaving this server leaves the link that led here, or
                // setup would connect straight back to it.
                SetupLinkRouting.abandon()
                router.leaveSignInForServerSetup()
            } label: {
                Label(.signInUseDifferentServer, systemImage: "server.rack")
            }
        }
    }

    private var serverMenu: some View {
        Menu {
            serverOptions
        } label: {
            MarqueeServerChipLabel(name: server.serverName, markURL: server.branding?.markURL)
        }
        .menuStyle(.button)
        .buttonStyle(.marqueePressable)
        .disabled(isBusy)
        .accessibilityLabel(.shellMarqueeServerChip(server.serverName))
    }

    #if os(iOS)
    /// Compact vertical-bar representation of `serverMenu` on Folded Duo and
    /// Open Duo landscape, sitting natively beneath the Back button in the
    /// trailing sidebar instead of floating next to the status indicators.
    private var verticalServerMenu: some View {
        Menu {
            serverOptions
        } label: {
            Label(server.serverName, systemImage: "server.rack")
        }
        .disabled(isBusy)
        .accessibilityLabel(.shellMarqueeServerChip(server.serverName))
    }
    #endif

    // MARK: - Options

    @ViewBuilder
    private var options: some View {
        if viewModel.discovery == .loading {
            loadingSkeleton
        } else {
            VStack(spacing: 0) {
                setupCodeSection

                // With a setup code offered, the screen is about continuing:
                // the other ways to sign in wait for "Use a different account".
                if !setupCode.hidesOtherSignIn {
                    otherSignIn
                }
            }
        }
    }

    /// Network and browser sign-in, the password form and the footnote.
    @ViewBuilder
    private var otherSignIn: some View {
        if !viewModel.networkProviders.isEmpty {
            networkButtons
            if let error = viewModel.networkSignInError {
                MarqueeErrorText(error.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
                    .accessibilityIdentifier("login.networkError")
            }
            if !viewModel.browserProviders.isEmpty || viewModel.showsPasswordForm {
                MarqueeLabeledDivider(text: AppLanguage.string(.signInDividerOr))
                    .padding(.vertical, 18)
            }
        }

        if !viewModel.browserProviders.isEmpty {
            providerButtons
            if viewModel.offersAccountChoice {
                differentAccountButton
                    .padding(.top, 6)
            }
        }

        if viewModel.offersNoSignIn {
            MarqueeErrorText(Self.noSignInText)
        }

        if viewModel.discovery == .failed {
            discoveryFailedRow
                .padding(.bottom, 14)
        }

        if viewModel.showsPasswordForm {
            if !viewModel.browserProviders.isEmpty {
                MarqueeLabeledDivider(text: AppLanguage.string(foldsPasswordForm ? LocalizedStringResource.signInDividerOr : .signInDividerOrPassword))
                    .padding(.vertical, 18)
            }
            if foldsPasswordForm {
                Button {
                    withAnimation(SiloTheme.springAnimation) { expandsPasswordForm = true }
                    focusedField = .username
                } label: {
                    Label(.tvSignInActionPassword, systemImage: "key")
                }
                .buttonStyle(.marqueePlain)
                .disabled(isBusy)
                // A provider's failure has no form to show it in.
                if let error = viewModel.error {
                    MarqueeErrorText(error.message)
                        .padding(.top, 14)
                }
            } else {
                passwordForm
            }
        } else if let error = viewModel.error {
            MarqueeErrorText(error.message)
                .padding(.top, 14)
        }

        footnote
    }

    // MARK: - Setup code (one-tap)

    /// "Continue as Alex" when a setup code came with the server; "Scan the
    /// code on your computer" when the server signs in with setup codes; and
    /// why a code didn't work, above the normal sign-in, which stays below.
    @ViewBuilder
    private var setupCodeSection: some View {
        switch setupCode.state {
        case .checking, .alreadySignedIn:
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: MarqueeMetrics.buttonHeight)
                .padding(.bottom, 18)
        case .offer(let name), .signingIn(let name):
            let signingIn = setupCode.state == .signingIn(name: name)
            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(.signInSetupCodeSignedInOnWeb(name))
                    // The address, not the name an admin typed: the real check
                    // of where this signs in. Wraps rather than truncating.
                    Text(.signInSetupCodeOnServer(SetupAddress.label(server.serverURL)))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("login.setupCode.server")
                }
                .font(.subheadline)
                .foregroundStyle(Color.siloOnSurface.opacity(0.7))
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    Task {
                        let route = router.authState
                        guard await setupCode.continueSignIn() else { return }
                        SetupLinkRouting.finish(setupCode.linkID ?? viewModel.setupLinkID)
                        // The person may have left this screen meanwhile.
                        guard router.authState == route else { return }
                        StartupContentPrefetcher.prefetchProfiles()
                        router.skipsSingleProfilePicker = true
                        router.showProfileSelection()
                    }
                } label: {
                    Text(signingIn ? LocalizedStringResource.tvSignInFormSubmitting : .signInSetupCodeContinueAs(name))
                }
                .buttonStyle(.marquee(.primary, isLoading: signingIn))
                .disabled(signingIn || isBusy)
                if let notice = setupCode.notice {
                    MarqueeErrorText(AppLanguage.string(Self.noticeText(notice)))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if setupCode.hidesOtherSignIn {
                    Button(.signInSetupCodeDifferentAccount) {
                        withAnimation(SiloTheme.springAnimation) { setupCode.useDifferentAccount() }
                    }
                    .buttonStyle(.marquee(.plain))
                    .disabled(signingIn)
                }
            }
            .padding(.bottom, 18)
        case .tryLater(let rateLimited):
            // Not a refusal: keep the code and let the person try again.
            VStack(alignment: .leading, spacing: 12) {
                MarqueeErrorText(AppLanguage.string(rateLimited ? .signInSetupCodeRateLimited : .signInSetupCodeUnavailable))
                Button(.commonRetry) { Task { await setupCode.retry() } }
                    .buttonStyle(.marquee(.glass))
            }
            .padding(.bottom, 18)
        case .refused, .wrongServer, .failed:
            VStack(alignment: .leading, spacing: 12) {
                MarqueeErrorText(AppLanguage.string(setupCodeProblem))
                scanCodeButton
            }
            .padding(.bottom, 18)
        case .none:
            if canScanCode {
                scanCodeButton
                    .padding(.bottom, 6)
                if !viewModel.networkProviders.isEmpty || !viewModel.browserProviders.isEmpty || viewModel.showsPasswordForm {
                    MarqueeLabeledDivider(text: AppLanguage.string(.signInDividerOr))
                        .padding(.vertical, 12)
                }
            }
        }
    }

    static func noticeText(_ notice: SetupCodeSignInModel.Notice) -> LocalizedStringResource {
        switch notice {
        case .failed: .signInSetupCodeFailed
        case .tryLater: .signInSetupCodeUnavailable
        case .rateLimited: .signInSetupCodeRateLimited
        }
    }

    /// A password, provider or one-tap sign-in is under way: nothing else
    /// may start, and the screen can't be left.
    private var isBusy: Bool { viewModel.isBusy || setupCode.isSigningIn }

    private var setupCodeProblem: LocalizedStringResource {
        switch setupCode.state {
        case .wrongServer: .signInSetupCodeWrongServer
        case .refused: .signInSetupCodeExpired
        default: .signInSetupCodeFailed
        }
    }

    private var canScanCode: Bool {
        #if os(iOS)
        setupCode.offersScan && SetupCodeScannerSheet.isAvailable
        #else
        false
        #endif
    }

    @ViewBuilder
    private var scanCodeButton: some View {
        if canScanCode {
            Button {
                showsCodeScanner = true
            } label: {
                Label(.signInSetupCodeScan, systemImage: "qrcode.viewfinder")
            }
            .buttonStyle(.marquee(.glass))
            .disabled(isBusy)
        }
    }

    /// With two or more providers the password form waits behind a button,
    /// so the providers stay the first thing on screen.
    private var foldsPasswordForm: Bool {
        viewModel.browserProviders.count >= 2 && !expandsPasswordForm
    }

    private var loadingSkeleton: some View {
        VStack(spacing: 14) {
            SkeletonCapsule().frame(height: MarqueeMetrics.buttonHeight)
            SkeletonCapsule().frame(width: 140, height: 10)
            SkeletonCapsule(cornerRadius: MarqueeMetrics.fieldCorner).frame(height: MarqueeMetrics.fieldHeight * 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(.signInLoadingOptions)
    }

    /// "Continue as <name>" per network provider: this device's owner signs
    /// in with no password and no browser. Discovery lists one only when the
    /// app reached the server through that provider's network, so when it
    /// shows it is the quickest way in and leads the screen.
    private var networkButtons: some View {
        VStack(spacing: 12) {
            ForEach(viewModel.networkProviders, id: \.id) { provider in
                let inFlight = viewModel.providerInFlight == provider.id
                Button {
                    signInWithNetworkIdentity(provider)
                } label: {
                    if inFlight {
                        Text(.tvSignInFormSubmitting)
                    } else {
                        MarqueeNetworkSignInLabel(provider: provider, serverURL: server.serverURL)
                    }
                }
                .buttonStyle(.marquee(.primary, isLoading: inFlight))
                .disabled(isBusy)
                .accessibilityLabel(inFlight ? AppLanguage.string(.tvSignInFormSubmitting) : NetworkSignIn.accessibilityLabel(for: provider))
                .accessibilityIdentifier("login.network.\(provider.id)")
            }
        }
    }

    /// One button per browser provider. Without a password form or a
    /// network sign-in the first is the screen's primary action.
    private var providerButtons: some View {
        VStack(spacing: 12) {
            ForEach(Array(viewModel.browserProviders.enumerated()), id: \.element.id) { index, provider in
                let isPrimary = index == 0 && !viewModel.showsPasswordForm && viewModel.networkProviders.isEmpty
                let inFlight = viewModel.providerInFlight == provider.id
                Button {
                    signIn(with: provider)
                } label: {
                    if inFlight {
                        Text(.signInProviderWaiting)
                    } else {
                        MarqueeProviderLabel(
                            title: SignInOptions.buttonTitle(for: provider),
                            name: SignInOptions.providerName(for: provider),
                            iconURL: SignInOptions.iconURL(for: provider, serverURL: server.serverURL)
                        )
                    }
                }
                .buttonStyle(.marquee(isPrimary ? .primary : .glass, isLoading: inFlight))
                .disabled(isBusy)
                .accessibilityIdentifier("login.provider.\(provider.id)")
            }
        }
    }

    /// "Use a different account": the provider is asked to let the person
    /// pick another provider account instead of reusing the one the system
    /// browser is signed in with.
    private var differentAccountButton: some View {
        Button(.signInDifferentAccount) {
            if viewModel.browserProviders.count == 1, let provider = viewModel.browserProviders.first {
                signIn(with: provider, choosingAccount: true)
            } else {
                choosesProviderForAccountSwitch = true
            }
        }
        .buttonStyle(.marqueePlain)
        .disabled(isBusy)
        .accessibilityIdentifier("login.differentAccount")
    }

    /// Discovery failed: the password form still shows, and this row says
    /// the providers may be missing and retries.
    private var discoveryFailedRow: some View {
        HStack(spacing: 10) {
            MarqueeErrorText(AppLanguage.string(.signInErrorOptionsUnavailable))
            Spacer(minLength: 8)
            Button(.commonRetry) {
                Task { await viewModel.loadSignInOptions() }
            }
            .buttonStyle(.marqueePressable)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Color.siloOnSurface)
            .disabled(isBusy)
            .accessibilityIdentifier("login.retryDiscovery")
        }
    }

    private var passwordForm: some View {
        VStack(spacing: 0) {
            MarqueeFieldGroup(isError: viewModel.error != nil) {
                MarqueeTextField(
                    systemImage: "person",
                    placeholder: AppLanguage.string(.tvSignInFormUsernamePlaceholder),
                    text: $viewModel.username,
                    focus: $focusedField,
                    equals: .username,
                    content: .username,
                    submitLabel: .next,
                    onSubmit: { focusedField = .password }
                )
                MarqueeTextField(
                    systemImage: "lock",
                    placeholder: AppLanguage.string(.tvSignInFormPasswordPlaceholder),
                    text: $viewModel.password,
                    focus: $focusedField,
                    equals: .password,
                    content: .password,
                    isSecure: true,
                    isError: viewModel.error != nil,
                    submitLabel: .go,
                    onSubmit: signIn
                )
            }
            .modifier(MarqueeShake(trigger: passwordFailures))

            if let error = viewModel.error {
                MarqueeErrorText(error.message)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 10)
                    .padding(.leading, 4)
            }

            if viewModel.offersPasswordReset {
                Button(.signInForgotLink) {
                    focusedField = nil
                    showsForgotPassword = true
                }
                .buttonStyle(.marqueePressable)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface.opacity(0.6))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 10)
                .padding(.trailing, 4)
                .disabled(isBusy)
                .accessibilityIdentifier("login.forgotPassword")
            }

            Button(action: signIn) {
                Text(viewModel.isLoading ? LocalizedStringResource.tvSignInFormSubmitting : .tvSignInFormSubmit)
            }
            .buttonStyle(.marquee(.primary, isLoading: viewModel.isLoading))
            .keyboardShortcut(.defaultAction)
            .disabled(isBusy)
            .padding(.top, 14)
        }
    }

    @ViewBuilder
    private var footnote: some View {
        if let options = viewModel.signInOptions {
            if options.browserProviders.isEmpty && options.showsPasswordForm && !viewModel.offersPasswordReset {
                footnoteText(.signInForgotPassword)
            } else if !options.browserProviders.isEmpty && !options.showsPasswordForm {
                footnoteText(.signInErrorPasswordOff)
            }
        }
    }

    private func footnoteText(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.siloOnSurface.opacity(0.4))
            .frame(maxWidth: .infinity)
            .padding(.top, 16)
    }

    // MARK: - Actions

    private func signIn() {
        guard !isBusy else { return }
        focusedField = nil
        Task {
            if await !viewModel.login(router: router) { passwordFailures += 1 }
        }
    }

    private func signInWithNetworkIdentity(_ provider: APIv2AuthProvider) {
        guard !isBusy else { return }
        focusedField = nil
        Task { await viewModel.signInWithNetworkIdentity(provider, router: router) }
    }

    private func signIn(with provider: APIv2AuthProvider, choosingAccount: Bool = false) {
        guard !isBusy else { return }
        focusedField = nil
        Task { await viewModel.signIn(with: provider, router: router, choosingAccount: choosingAccount) }
    }
}

// MARK: - Small pieces

/// A loading placeholder with a soft shimmer.
struct SkeletonCapsule: View {
    var cornerRadius: CGFloat = 999
    @State private var shimmer = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.white.opacity(0.08))
            .overlay {
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.10), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width)
                        .offset(x: shimmer ? geo.size.width : -geo.size.width)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: false)) { shimmer = true }
            }
    }
}
#endif
