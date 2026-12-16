import SwiftUI

#if !os(tvOS)
import LocalAuthentication

struct ServerSetupView: View {
    var router: AppRouter
    @State private var viewModel = ServerSetupViewModel()
    @State private var discovery = ServerDiscovery()
    @State private var connecting = false
    @State private var destination: SyncDestination?
    @State private var showsSyncRestore = false
    @State private var transferLabel: LocalizedStringResource?
    @State private var store = SyncStore.shared
    @FocusState private var focusedField: Field?
    @Environment(\.locale) private var locale
    /// Whether Continue was pressed with the keyboard up. Recents stay hidden
    /// for that attempt so they don't pop in as the screen fades to sign-in.
    @State private var submittedWithKeyboard = false

    private enum Field: Hashable { case host, port }

    private var recentServers: [ServerEntry] {
        ServerRegistry.shared.entries
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
            .prefix(3)
            .map { $0 }
    }

    var body: some View {
        // With a saved account to go back to ("Add a server" from the
        // picker), setup can be left again.
        stage
        .animation(.easeInOut(duration: 0.2), value: viewModel.error)
        .animation(.easeInOut(duration: 0.2), value: viewModel.discoveryError)
        .animation(SiloTheme.springAnimation, value: viewModel.showsAdvancedOptions)
        .animation(.easeOut(duration: 0.25), value: focusedField)
        .animation(.easeInOut(duration: 0.2), value: discovery.servers)
        .sensoryFeedback(.error, trigger: viewModel.error) { _, error in error != nil }
        .sensoryFeedback(.error, trigger: viewModel.discoveryError) { _, error in error != nil }
        .serverInsecurePromptAlert(viewModel, router: router)
        .onAppear {
            MarqueeScene.shared.showGeneric()
            connecting = router.canReturnToPicker
            try? store.load()
            transferLabel = nil
            if store.canReceiveDevice, SyncPlatformTransfer.available {
                let context = LAContext()
                let biometrics = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
                switch biometrics ? context.biometryType : .none {
                case .faceID: transferLabel = .siloSyncContinueFace
                case .touchID: transferLabel = .siloSyncContinueTouch
                default: transferLabel = .siloSyncOpenTransferred
                }
            }
            // A TV sign-in link for a server this app lacks lands here with
            // that server's address filled in.
            consumePrefill()
            if connecting { discovery.start() }
        }
        .sheet(item: $destination, onDismiss: consumePrefill) { target in
            SyncSettings(destination: target)
        }
        .sheet(isPresented: $showsSyncRestore, onDismiss: consumePrefill) {
            SyncRestoreView(onConnectServer: {
                showsSyncRestore = false
                connecting = true
            })
        }
        .onChange(of: connecting) { _, active in
            if active { discovery.start() } else { discovery.stop() }
        }
        .onDisappear {
            discovery.stop()
            viewModel.cancelConnect()
        }
        .keepsSubmittedServerInputs(viewModel)
    }

    @ViewBuilder
    private var stage: some View {
        #if os(iOS)
        MarqueeStage(scrim: .bottom, frostStart: 0.30,
                     onBack: router.canReturnToPicker && !viewModel.isLoading ? { router.returnToPicker() } : nil) {
            setupContent
        }
        .toolbar {
            if router.canReturnToPicker {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        router.returnToPicker()
                    } label: {
                        Label(.commonBack, systemImage: "chevron.backward")
                    }
                    .disabled(viewModel.isLoading)
                    .accessibilityLabel(Text(.commonBack))
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    SiloWordmarkView(width: 92)
                }
                .siloHorizontalOnlyAxis()
                .siloHiddenToolbarBackground()
            }
            if viewModel.isLoading {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        viewModel.cancelConnect()
                    } label: {
                        Label(.commonCancel, systemImage: "xmark")
                    }
                }
            }
        }
        .marqueeTransparentNavigation(showsNavigationBar: true)
        #else
        MarqueeStage(scrim: .bottom, frostStart: 0.30,
                     onBack: router.canReturnToPicker && !viewModel.isLoading ? { router.returnToPicker() } : nil) {
            MarqueeTopBar {
                if router.canReturnToPicker {
                    MarqueeIconButton(systemImage: "chevron.backward", accessibilityLabel: AppLanguage.string(.commonBack)) {
                        router.returnToPicker()
                    }
                    .disabled(viewModel.isLoading)
                } else {
                    SiloWordmarkView(width: 92)
                }
            } trailing: {
                // Back and swipe-back wait for a connect; this stops it.
                if viewModel.isLoading {
                    Button(.commonCancel) { viewModel.cancelConnect() }
                        .buttonStyle(.marquee(.plain, fullWidth: false))
                        // The label, not the button's padding, meets the column's edge.
                        .padding(.trailing, -MarqueeMetrics.buttonPadding)
                }
            }
        } content: {
            setupContent
        }
        .marqueeTransparentNavigation()
        #endif
    }

    @ViewBuilder
    private var setupContent: some View {
        if connecting {
            serverFields
            if !router.canReturnToPicker && !viewModel.isLoading {
                Button(.commonBack) { connecting = false }
                    .buttonStyle(.marquee(.plain))
            }
        } else {
            let transferred = transferLabel != nil && store.canReceiveDevice
            let resuming = store.enabled || !store.restoringAccounts.isEmpty
            MarqueeHeadline(
                title: AppLanguage.string(transferred ? .siloSyncWelcomeBack : .siloSyncWelcomeTitle),
                lead: AppLanguage.string(transferred ? .siloSyncTransferredHelp : .siloSyncWelcomeBody)
            )
            VStack(spacing: 12) {
                if let transferLabel, store.canReceiveDevice {
                    Button(transferLabel) { destination = .transfer }
                        .buttonStyle(.marquee(.primary))
                }
                if resuming {
                    Button(.siloSyncRestoreAccounts) { showsSyncRestore = true }
                        .buttonStyle(.marquee(.primary))
                    Button(.siloSyncConnectServer) { connecting = true }
                        .buttonStyle(.marquee(.glass))
                    Button(.siloSyncMoreOptions) { destination = store.enabled ? .settings : .options }
                        .buttonStyle(.marquee(.plain))
                } else {
                    Button(.siloSyncConnectServer) { connecting = true }
                        .buttonStyle(.marquee(transferred ? .glass : .primary))
                    Button {
                        showsSyncRestore = true
                    } label: {
                        Label(.siloSyncSignIn, systemImage: "person.badge.key")
                    }
                    .buttonStyle(.marquee(.glass))
                    Button(.siloSyncJoin, systemImage: "qrcode.viewfinder") { destination = .join }
                        .buttonStyle(.marquee(.plain))
                }
            }
            .padding(.top, 22)
        }
    }

    @ViewBuilder
    private var serverFields: some View {
        MarqueeHeadline(title: AppLanguage.string(.setupConnectHeadline), lead: AppLanguage.string(.setupBody))

        MarqueeTextField(
            systemImage: "globe",
            placeholder: AppLanguage.string(.setupPlaceholder),
            text: $viewModel.host,
            focus: $focusedField,
            equals: .host,
            content: .url,
            showsClearButton: true,
            isError: viewModel.error != nil,
            // Not disabled while connecting: a disabled field drops the
            // keyboard, which shifts the whole column mid-transition.
            submitLabel: .go,
            onSubmit: connect
        )
        .padding(.top, 20)

        if let error = viewModel.error {
            MarqueeErrorText(error.message)
                .padding(.top, 10)
                .padding(.leading, 4)
        }

        advancedOptions
            .padding(.top, 12)

        if focusedField == nil {
            Button(.siloSyncJoin, systemImage: "qrcode.viewfinder") { destination = .join }
                .buttonStyle(.marquee(.plain, fullWidth: false))
                .padding(.top, 10)
                .disabled(viewModel.isLoading)
        }

        // Found servers and recents are for picking before typing; while
        // the address field has the keyboard, the field and Continue need
        // the room.
        if focusedField == nil, !(viewModel.isLoading && submittedWithKeyboard) {
            DiscoveredServerList(
                servers: discovery.servers,
                isConnecting: viewModel.isLoading,
                connectingID: viewModel.connectingServerID
            ) { server in
                // A keyboard submit that failed earlier must not hide the
                // lists while this connect runs.
                submittedWithKeyboard = false
                viewModel.begin { await viewModel.connect(to: server, router: router) }
            }
            .padding(.top, 22)
            if let error = viewModel.discoveryError {
                MarqueeErrorText(error.message)
                    .padding(.top, 10)
                    .padding(.leading, 4)
            }
        }

        if !recentServers.isEmpty, focusedField == nil, !(viewModel.isLoading && submittedWithKeyboard) {
            Text(.setupRecent)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                .padding(.top, 22)
                .padding(.leading, 2)
                .padding(.bottom, 10)
            recentList
                .disabled(viewModel.isLoading)
        }

        Button(action: connect) {
            Text(viewModel.isLoading ? LocalizedStringResource.setupConnecting : .setupContinue)
        }
        .buttonStyle(.marquee(.primary, isLoading: viewModel.isLoading))
        .disabled(viewModel.isLoading)
        .keyboardShortcut(.defaultAction)
        .padding(.top, 22)
    }

    /// The keyboard stays up while connecting: dismissing it would shift the
    /// whole column just before the screen changes, and on an error the
    /// address is ready to edit.
    private func connect() {
        guard !viewModel.isLoading else { return }
        submittedWithKeyboard = focusedField != nil
        viewModel.begin { await viewModel.connect(router: router) }
    }

    // MARK: - Advanced options

    @ViewBuilder
    private var advancedOptions: some View {
        Button {
            viewModel.showsAdvancedOptions.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "gearshape")
                Text(.setupAdvancedShow)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .rotationEffect(.degrees(viewModel.showsAdvancedOptions ? 180 : 0))
            }
            .font(.system(size: 14))
            .foregroundStyle(Color.siloOnSurface.opacity(0.62))
            .padding(.leading, 4)
            .frame(minHeight: 32)
        }
        .buttonStyle(.marqueePressable)
        .disabled(viewModel.isLoading)
        .accessibilityValue(viewModel.showsAdvancedOptions ? LocalizedStringResource.setupAdvancedExpanded : .setupAdvancedCollapsed)

        if viewModel.showsAdvancedOptions {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 0) {
                    HStack {
                        Text(.setupProtocolField)
                        Spacer()
                        Picker(.setupProtocolField, selection: $viewModel.selectedScheme) {
                            ForEach(ServerSetupScheme.allCases) { scheme in
                                Text(scheme.label).tag(scheme)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 190)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: MarqueeMetrics.fieldHeight)
                    Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
                    HStack {
                        Text(.setupPortField)
                        Spacer()
                        TextField(text: $viewModel.port, prompt: Text(.setupPortAuto)) { Text(.setupPortAuto) }
                            .multilineTextAlignment(.trailing)
                            .focused($focusedField, equals: .port)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                            .frame(width: 120)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: MarqueeMetrics.fieldHeight)
                }
                .font(.system(size: MarqueeMetrics.fieldFont))
                .foregroundStyle(Color.siloOnSurface)
                .background(
                    RoundedRectangle(cornerRadius: MarqueeMetrics.fieldCorner, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                        .overlay(
                            RoundedRectangle(cornerRadius: MarqueeMetrics.fieldCorner, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        )
                )
                Text(.setupAdvancedHint)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.siloOnSurface.opacity(0.4))
                    .padding(.leading, 4)
            }
            .padding(.top, 8)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    // MARK: - Recent servers

    private var recentList: some View {
        ServerPickerList(recentServers) { server in
            ServerPickerRow(
                name: server.displayName,
                markName: server.fetchedName,
                markURL: ServerBrandingCache.branding(for: server.url)?.markURL,
                detail: ServerBranding.hostLabel(server.url)
            ) {
                viewModel.useRecent(server.url)
                connect()
            }
        }
    }

    private func consumePrefill() {
        if let prefill = router.consumeServerSetupPrefill() {
            viewModel.host = prefill
            connecting = true
        }
    }
}
#endif
