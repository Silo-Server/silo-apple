#if os(tvOS)
import SwiftUI

struct TVServerSetupView: View {
    var router: AppRouter
    private let route: AppRouter.AuthState

    init(router: AppRouter) {
        self.router = router
        route = router.authState
    }

    @State private var viewModel = ServerSetupViewModel()
    @State private var discovery = ServerDiscovery()
    @State private var syncServices = false
    private enum Page { case welcome, remote, address }
    @State private var page = Page.welcome
    @State private var hasAdvanced = false
    @FocusState private var focusedField: Field?
    @Environment(\.locale) private var locale
    /// Where focus goes once the system keyboard closes after Done.
    @State private var focusAfterKeyboard: Field?

    private enum Field: Hashable {
        case enterAddress
        case host
        case advanced
        case scheme(ServerSetupScheme)
        case port
        case connect
        case back
    }

    private static var tvName: String {
        let name = UIDevice.current.name
        return name.isEmpty ? "Apple TV" : name // D44: a device name, not translated
    }

    var body: some View {
        ZStack {
            switch page {
            case .welcome:
                SyncTVView(
                    setupRoute: route,
                    useRemote: { page = .remote },
                    backToProfiles: canReturnToPicker ? returnToPicker : nil,
                    onSuccess: openPairedAccount
                )
            case .remote:
                remote
            case .address:
                manualEntry
            }
        }
        .onAppear {
            MarqueeScene.shared.showGeneric()
            discovery.start()
        }
        .fullScreenCover(isPresented: $syncServices) { SyncServiceEditor { _ in } }
        .onDisappear {
            discovery.stop()
            viewModel.cancelConnect()
        }
        .serverInsecurePromptAlert(viewModel, router: router)
    }

    /// After a phone finishes (contract §B.7). One account signed in opens
    /// its picker, where a single profile without a PIN opens directly.
    /// Several make the first one that signed in the open account (the last
    /// one is active now), then show Change Account over its picker: the
    /// rail starts on the active server, so on that account's server, and
    /// focus on its card, which is the current one. Back opens its picker.
    private func openPairedAccount(_ accounts: [ReceiverPairingCoordinator.CommittedAccount]) {
        guard !hasAdvanced else { return }
        hasAdvanced = true
        switch PairingSessionEnd(committed: accounts) {
        case .nothingSignedIn, .openPicker:
            router.skipsSingleProfilePicker = true
            router.showProfileSelection()
        case .changeAccount(let first):
            Task {
                if AuthService.shared.activeAccount?.localAccountId != first.localAccountId
                    || ServerRegistry.shared.activeServerId != first.serverId {
                    // Failing that, Change Account still shows, with the
                    // account the phone sent last as the current one.
                    try? await AccountSessions.switchTo(account: first.localAccountId, onServer: first.serverId)
                }
                ChangeAccountModel.shared.reload()
                // The picker under Change Account waits for a choice: it
                // must not open a single profile behind the screen.
                router.skipsSingleProfilePicker = false
                router.pickerRequestedByPerson = true
                router.withoutStackCrossfade {
                    router.showProfileSelection()
                    router.showChangeAccount()
                }
            }
        }
    }

    private var remote: some View {
        MarqueeTVScreen {
            MarqueeTVStatusChip(text: Self.tvName, systemImage: "appletv")
        } copy: {
            Text(.siloSyncConnectServer)
                .font(.system(size: MarqueeMetrics.heroFont, weight: .heavy))
                .foregroundStyle(Color.siloOnSurface)
                .accessibilityAddTraits(.isHeader)
            DiscoveredServerList(
                servers: discovery.servers,
                isConnecting: viewModel.isLoading,
                connectingID: viewModel.connectingServerID
            ) { server in
                viewModel.begin { await viewModel.connect(to: server, router: router) }
            }
            .padding(.top, 18)
            if let error = viewModel.discoveryError?.message {
                MarqueeErrorText(error)
                    .frame(width: 760, alignment: .leading)
                    .padding(.top, 16)
            }
            Button {
                guard !viewModel.isLoading else { return }
                viewModel.clearError()
                page = .address
            } label: {
                Label(.setupPhoneEnterAddress, systemImage: "globe")
            }
            .buttonStyle(.marquee(.primary, fullWidth: false))
            .focused($focusedField, equals: .enterAddress)
            .padding(.top, 28)

            Button(.siloSyncServices) {
                guard !viewModel.isLoading else { return }
                syncServices = true
            }
            .buttonStyle(.marquee(.plain, fullWidth: false))
            .padding(.top, 14)
            Button(.commonBack, action: leaveRemote)
                .buttonStyle(.marquee(.plain, fullWidth: false))
        } card: {
            TVTypeOnPhoneCard()
        }
        .defaultFocus($focusedField, .enterAddress, priority: .userInitiated)
        .marqueeTVSeedFocus($focusedField, .enterAddress)
        .onExitCommand(perform: leaveRemote)
        .animation(.easeOut(duration: 0.32), value: discovery.servers)
        .animation(.easeInOut(duration: 0.2), value: viewModel.discoveryError)
    }

    // MARK: - Enter the address

    private var manualEntry: some View {
        MarqueeTVScreen {
            MarqueeTVStatusChip(text: Self.tvName, systemImage: "appletv")
        } copy: {
            Text(.setupHeadline)
                .font(.system(size: MarqueeMetrics.heroFont, weight: .heavy))
                .kerning(-2)
                .foregroundStyle(Color.siloOnSurface)
                .accessibilityAddTraits(.isHeader)
            MarqueeTVBody(AppLanguage.string(.setupBody))
                .padding(.top, 22)

            MarqueeTVField(
                systemImage: "globe",
                placeholder: AppLanguage.string(.setupPlaceholder),
                text: $viewModel.host,
                focus: $focusedField,
                equals: .host,
                content: .url,
                isError: viewModel.error != nil && viewModel.error?.field != .port
            )
            .frame(width: 760)
            .padding(.top, 40)
            .onSubmit { focusAfterKeyboard = .connect }

            if let error = viewModel.error?.message {
                MarqueeErrorText(error)
                    .frame(width: 760, alignment: .leading)
                    .padding(.top, 16)
            }

            Button {
                viewModel.showsAdvancedOptions.toggle()
            } label: {
                Label(viewModel.showsAdvancedOptions ? LocalizedStringResource.setupAdvancedHide : .setupAdvancedShow, systemImage: "gearshape")
            }
            .buttonStyle(.marquee(.plain, fullWidth: false, compact: true))
            .focused($focusedField, equals: .advanced)
            // Full width, so Up from the port field lands here rather than
            // skipping to the address.
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            .padding(.top, 18)

            if viewModel.showsAdvancedOptions {
                HStack(spacing: 14) {
                    ForEach(ServerSetupScheme.allCases) { scheme in
                        Button {
                            viewModel.selectedScheme = scheme
                        } label: {
                            HStack(spacing: 8) {
                                if viewModel.selectedScheme == scheme {
                                    Image(systemName: "checkmark")
                                }
                                Text(scheme.label)
                            }
                        }
                        .buttonStyle(.marquee(.glass, fullWidth: false, compact: true))
                        .focused($focusedField, equals: .scheme(scheme))
                    }
                    MarqueeTVField(
                        systemImage: "number",
                        placeholder: AppLanguage.string(.setupPortPlaceholder),
                        text: $viewModel.port,
                        focus: $focusedField,
                        equals: .port,
                        content: .number,
                        isError: viewModel.error?.field == .port
                    )
                    .frame(width: 250)
                    .onSubmit { focusAfterKeyboard = .connect }
                }
                .padding(.top, 14)
                .focusSection()
                // Entering the row lands on the chosen protocol, not whichever
                // button sits under the toggle.
                .defaultFocus($focusedField, .scheme(viewModel.selectedScheme), priority: .userInitiated)
            }

            HStack(spacing: 22) {
                Button {
                    connect()
                } label: {
                    Text(viewModel.isLoading ? LocalizedStringResource.setupConnecting : .setupConnect)
                }
                .buttonStyle(.marquee(.primary, fullWidth: false, isLoading: viewModel.isLoading))
                .focused($focusedField, equals: .connect)

                Button(action: leaveManualEntry) {
                    Text(viewModel.isLoading ? LocalizedStringResource.commonCancel : .commonBack)
                }
                .buttonStyle(.marquee(.plain, fullWidth: false))
                .focused($focusedField, equals: .back)
            }
            // Full width, so Down from the port field at the far end of the
            // row above still reaches the row; entering it lands on Connect.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 40)
            .focusSection()
            .defaultFocus($focusedField, .connect, priority: .userInitiated)
        } card: {
            TVTypeOnPhoneCard()
        }
        .defaultFocus($focusedField, .host, priority: .userInitiated)
        .marqueeTVFocusAfterKeyboard($focusedField, pending: $focusAfterKeyboard)
        .onExitCommand(perform: leaveManualEntry)
        .animation(SiloTheme.springAnimation, value: viewModel.showsAdvancedOptions)
        .animation(.easeInOut(duration: 0.2), value: viewModel.error)
        .keepsSubmittedServerInputs(viewModel)
    }

    /// "Add a server" from the picker can be left again while another
    /// saved account can be chosen. Not when this screen was pushed from
    /// the server list, where Menu pops it.
    private var canReturnToPicker: Bool {
        route == .needsServerSetup && router.canReturnToPicker
    }

    private func returnToPicker() {
        router.returnToPicker()
    }

    private func leaveRemote() {
        guard !viewModel.isLoading else {
            viewModel.cancelConnect()
            return
        }
        viewModel.clearError()
        page = .welcome
    }

    /// Back and Menu on manual entry. Leaving mid-probe would let a late
    /// connect pull the app on, so while one runs they stop it and stay; the
    /// way back opens once it has ended.
    private func leaveManualEntry() {
        guard !viewModel.isLoading else {
            viewModel.cancelConnect()
            return
        }
        viewModel.clearError()
        page = .remote
    }

    private func connect() {
        guard !viewModel.isLoading else { return }
        viewModel.begin { await viewModel.connect(router: router) }
    }
}
#endif
