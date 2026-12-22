import SwiftUI

#if !os(tvOS)
/// First screen when no server is configured, over the brand light: Scan
/// setup code (devices with a camera) and Paste, servers found nearby, recent
/// servers, then the address field last, with protocol and port under
/// "Advanced options". On iPhone the phone *is* the companion, so there is no
/// pairing card here (it overlays from `ContentView` when a TV is nearby).
struct ServerSetupView: View {
    var router: AppRouter
    @State private var viewModel = ServerSetupViewModel()
    @State private var discovery = ServerDiscovery()
    @FocusState private var focusedField: Field?
    @Environment(\.locale) private var locale
    /// Whether Continue was pressed with the keyboard up. Recents stay hidden
    /// for that attempt so they don't pop in as the screen fades to sign-in.
    @State private var submittedWithKeyboard = false
    @State private var showsScanner = false
    /// What the scanner read. It connects once the sheet has gone, so the
    /// connect's progress and any error show on this screen, not under the
    /// closing sheet (a connect started in the scanner's callback was seen
    /// to end with neither on iOS 27).
    @State private var scannedInput: SetupInput?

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
            discovery.start()
            // A TV sign-in link for a server this app lacks lands here with
            // that server's address filled in.
            let prefill = router.consumeServerSetupPrefill()
            if let prefill { viewModel.host = prefill }
            takeAppClipHandoff(hasPrefill: prefill != nil)
        }
        #if os(iOS)
        // A setup link opened while this screen already shows.
        .onChange(of: SetupLinkRouting.shared.arrivals) { _, _ in takeAppClipHandoff(hasPrefill: false) }
        // The app left setup and came straight back for the link, and this
        // screen stayed on from before: it is still showing the connect that
        // got through. It settles and takes the link again; a new screen
        // takes it in onAppear.
        .onChange(of: SetupLinkRouting.shared.reopens) { _, _ in
            guard viewModel.settleAfterConnectLeft() else { return }
            takeAppClipHandoff(hasPrefill: false)
        }
        #endif
        .onDisappear {
            discovery.stop()
            viewModel.cancelConnect()
        }
        .keepsSubmittedServerInputs(viewModel)
        #if os(iOS)
        .sheet(isPresented: $showsScanner, onDismiss: {
            if let input = scannedInput {
                scannedInput = nil
                use(input)
            }
        }) {
            SetupCodeScannerSheet { scannedInput = $0 }
        }
        #endif
    }

    @ViewBuilder
    private var stage: some View {
        #if os(iOS)
        MarqueeStage(scrim: .bottom, frostStart: 0.30,
                     onBack: router.canReturnToPicker && !viewModel.isLoading ? { dropLink(); router.returnToPicker() } : nil) {
            setupContent
        }
        .toolbar {
            if router.canReturnToPicker {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dropLink()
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
                        dropLink()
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
                     onBack: router.canReturnToPicker && !viewModel.isLoading ? { dropLink(); router.returnToPicker() } : nil) {
            MarqueeTopBar {
                if router.canReturnToPicker {
                    MarqueeIconButton(systemImage: "chevron.backward", accessibilityLabel: AppLanguage.string(.commonBack)) {
                        dropLink()
                        router.returnToPicker()
                    }
                    .disabled(viewModel.isLoading)
                } else {
                    SiloWordmarkView(width: 92)
                }
            } trailing: {
                // Back and swipe-back wait for a connect; this stops it.
                if viewModel.isLoading {
                    Button(.commonCancel) { dropLink(); viewModel.cancelConnect() }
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
        MarqueeHeadline(title: AppLanguage.string(.setupConnectHeadline), lead: AppLanguage.string(leadText))

        // Scan, paste and found servers come before typing. While the address
        // field has the keyboard, the field and Continue need the room.
        let showsPicks = focusedField == nil && !(viewModel.isLoading && submittedWithKeyboard)
        if showsPicks {
            scanAndPaste
                .padding(.top, 20)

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

            if !recentServers.isEmpty {
                Text(.setupRecent)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                    .padding(.top, 22)
                    .padding(.leading, 2)
                    .padding(.bottom, 10)
                recentList
                    .disabled(viewModel.isLoading)
            }
        }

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
        .padding(.top, 22)

        if let error = viewModel.error {
            MarqueeErrorText(error.message)
                .padding(.top, 10)
                .padding(.leading, 4)
        }

        advancedOptions
            .padding(.top, 12)

        Button(action: connect) {
            Text(viewModel.isLoading ? LocalizedStringResource.setupConnecting : .setupContinue)
        }
        .buttonStyle(.marquee(.primary, isLoading: viewModel.isLoading))
        .disabled(viewModel.isLoading)
        .keyboardShortcut(.defaultAction)
        .padding(.top, 22)
    }

    private var canScan: Bool {
        #if os(iOS)
        SetupCodeScannerSheet.isAvailable
        #else
        false
        #endif
    }

    private var leadText: LocalizedStringResource {
        canScan ? .setupScanOrPasteBody : .setupBody
    }

    /// "Scan setup code" (devices with a camera) beside the system paste
    /// control, which reads the clipboard only when pressed, so no paste
    /// prompt shows. With Universal Clipboard, Copy address on a Mac pastes
    /// here. Scan takes the rest of the row so it ends with the cards below.
    private var scanAndPaste: some View {
        HStack(spacing: 12) {
            #if os(iOS)
            if canScan {
                Button {
                    showsScanner = true
                } label: {
                    Label(.setupScanButton, systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.marquee(.glass))
            }
            MarqueePasteButton { text in use(SetupInput.pasted(text)) }
                .fixedSize()
                .opacity(viewModel.isLoading ? 0.45 : 1)
            if !canScan { Spacer(minLength: 0) }
            #else
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in use(SetupInput.pasted(text)) }
            }
            .buttonBorderShape(.capsule)
            .labelStyle(.titleAndIcon)
            Spacer(minLength: 0)
            #endif
        }
        .disabled(viewModel.isLoading)
    }

    /// After the App Clip, or a setup link opened in the app, connects to
    /// the server the link named, so sign-in opens with that server filled
    /// in and, when the link carried a code, offers "Continue as …". The
    /// link wins even when other accounts are saved; Back still returns to
    /// Change Account. A server that couldn't be reached is tried again
    /// here; if it still fails, its address stays in the field with the
    /// error. The link stays saved until sign-in for it finishes: a launch
    /// that re-routes meanwhile (a late check of a server that's down)
    /// brings setup back for it. Back or Cancel drops it, and it stops
    /// reopening setup after ten minutes.
    private func takeAppClipHandoff(hasPrefill: Bool) {
        #if os(iOS)
        guard let handoff = SetupHandoffStore.peekForFirstLaunch(hasPrefill: hasPrefill) else { return }
        SetupLinkRouting.shared.follow(handoff)
        viewModel.link = ServerSetupViewModel.Link(id: handoff.id, server: handoff.server)
        // The code waits for the sign-in screen with the link's one expiry
        // and what the Clip verified; a link without one clears any other.
        PendingSetupCode.shared.clear()
        if let code = handoff.usableCode(), let expires = handoff.codeExpires {
            PendingSetupCode.shared.hold(code, server: handoff.server, expires: expires, linkID: handoff.id,
                                         verifiedServerID: handoff.serverID)
        }
        // The newest link wins, even over a connect already running.
        focusedField = nil
        submittedWithKeyboard = false
        viewModel.replaceConnect { [viewModel, router] in
            await viewModel.connect(scanned: handoff.server, router: router)
        }
        #endif
    }

    /// Back or Cancel: the person is done with what setup was connecting to.
    /// The running connect stops, and the link being followed and any code
    /// waiting for sign-in go with it.
    private func dropLink() {
        viewModel.cancelConnect()
        viewModel.link = nil
        SetupLinkRouting.abandon()
    }

    /// Connects to what a scan or paste gave, as if picked or typed.
    private func use(_ input: SetupInput) {
        guard !viewModel.isLoading else { return }
        focusedField = nil
        switch input {
        case .server(let address, let appCode):
            submittedWithKeyboard = false
            // The sign-in screen offers "Continue as …" with it (one-tap, D1).
            if let appCode {
                PendingSetupCode.shared.hold(appCode, server: address)
            } else {
                PendingSetupCode.shared.clear()
            }
            viewModel.begin { await viewModel.connect(scanned: address, router: router) }
        case .typed(let text):
            viewModel.host = text
            connect()
        case .notSilo:
            return
        case .refusedLink:
            viewModel.refuse(AppLanguage.string(.setupScanNotSilo))
        }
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
}
#endif
