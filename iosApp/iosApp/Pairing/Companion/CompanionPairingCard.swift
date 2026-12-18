#if os(iOS)
import SwiftUI

/// The native-style companion pairing card: rises from the bottom over a dimmed
/// app and runs the whole flow for one discovered TV — discovery, server
/// selection, match-code confirm, progress, result — beneath a consistent
/// header. Pure presentation: the coordinator owns the transport
/// (`CompanionPairingCoordinator.connect(to:)`).
struct CompanionPairingCard: View {
    private let nearby: DiscoveredTV?
    private let name: String
    private let alreadyChosen: Bool

    init(tv: DiscoveredTV, server: ServerEntry? = nil, alreadyChosen: Bool = false,
         onDismiss: @escaping () -> Void, offerWithdrawn: Bool = false) {
        nearby = tv
        name = SyncDevicePeer.display(tv.name)
        self.alreadyChosen = alreadyChosen
        self.server = server
        self.onDismiss = onDismiss
        self.offerWithdrawn = offerWithdrawn
    }

    init(name: String, coordinator: CompanionPairingCoordinator, onDismiss: @escaping () -> Void) {
        nearby = nil
        alreadyChosen = true
        self.name = SyncDevicePeer.display(name)
        self.onDismiss = onDismiss
        _coordinator = State(initialValue: coordinator)
        _started = State(initialValue: true)
    }
    /// A sign-in TV's own server; nil for a setup TV (the user chooses).
    var server: ServerEntry? = nil
    /// Any exit — Not Now, Cancel mid-flow, Done, Close. The modifier records
    /// a per-setup-session dismissal so the card doesn't immediately re-latch;
    /// mid-flow retry lives INSIDE the card ("Try Again" on the error step).
    var onDismiss: () -> Void
    /// The TV no longer advertises what this card offers (it left the
    /// sign-in or setup screen, or started a new session). An offer the user
    /// hasn't acted on is withdrawn; a flow already under way keeps running
    /// and reports its own result.
    var offerWithdrawn: Bool = false

    @State private var coordinator: CompanionPairingCoordinator?
    @State private var startupTask: Task<Void, Never>?
    @State private var selection: Set<CompanionAccountChoice> = []
    @State private var seededSelection = false
    /// A sign-in TV: the signed-in accounts on its server, and the one to
    /// sign it in as (decision D3: one).
    @State private var signInAccounts: [CompanionAccountOption] = []
    @State private var signInChoice: CompanionAccountChoice?
    @State private var started = false
    @State private var appeared = false
    @State private var finishingReview = false
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(appeared ? 0.45 : 0)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { if !started { dismiss() } }
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(.companionDismiss)
                .accessibilityHidden(started)

            card
                .siloFormWidth(540)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                .offset(y: appeared ? 0 : 700)
        }
        .onAppear {
            if alreadyChosen, !started, server == nil { setUp() }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { appeared = true }
        }
        .onChange(of: offerWithdrawn) { _, withdrawn in
            if withdrawn, !started { dismiss() }
        }
        .onDisappear {
            startupTask?.cancel()
            startupTask = nil
            Task { [coordinator] in await coordinator?.cancel() }
        }
    }

    // MARK: - Card shell

    private var card: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.white.opacity(0.25))
                .frame(width: 38, height: 5)
                .padding(.top, 10)
                .padding(.bottom, 18)
            // The step as laid out when it fits. Otherwise (large text, a
            // short screen, a long summary) the whole step scrolls, so its
            // actions stay reachable.
            ViewThatFits(in: .vertical) {
                paddedStep(scrollsWhole: false)
                ScrollView { paddedStep(scrollsWhole: true) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(maxWidth: .infinity)
        .siloGlass(in: RoundedRectangle(cornerRadius: 30, style: .continuous), fallback: .regularMaterial)
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 1)
        )
        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: coordinator?.state)
        .onChange(of: coordinator?.state, initial: true) { _, state in
            if case .finished = state, finishingReview, coordinator?.missingInbox != true {
                dismiss()
                return
            }
            if case let .pickAccounts(_, sections) = state, !seededSelection {
                let chooser = coordinator?.chooser ?? CompanionAccountChooser(
                    isRoku: nearby?.isRoku == true,
                    acceptsSeveralAccounts: nearby?.acceptsSeveralAccounts == true
                )
                selection = chooser.defaultSelection(
                    in: sections,
                    activeServerId: ServerRegistry.shared.activeServerId
                )
                seededSelection = true
            }
        }
        .sensoryFeedback(trigger: coordinator?.state) { _, state in
            switch state {
            case let .finished(signedIn, failed):
                if signedIn.isEmpty { return .error }
                return failed.isEmpty ? .success : .warning
            case .error: return .error
            default: return nil
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: started)
    }

    private func paddedStep(scrollsWhole: Bool) -> some View {
        stepContent(scrollsWhole: scrollsWhole)
            .padding(.horizontal, 22)
            .padding(.bottom, 22)
    }

    /// `scrollsWhole`: the step sits in a scroll view, so the account list
    /// doesn't scroll on its own.
    @ViewBuilder private func stepContent(scrollsWhole: Bool) -> some View {
        if !started {
            discovery
        } else {
            switch coordinator?.state ?? .connecting {
            case .connecting:
                progressStep(title: .companionConnecting, subtitle: name)
            case let .pickAccounts(_, sections):
                accountPicker(sections, listScrolls: !scrollsWhole)
            case let .confirmMatch(_, serverName, serverHost, accountName, code, _, step):
                confirm(serverName: serverName, serverHost: serverHost, accountName: accountName,
                        code: code, step: step)
            case let .working(progress):
                progressStep(title: server == nil ? LocalizedStringResource.companionSetupProgressTitle : .companionSigninProgressTitle, subtitle: progress)
            case let .reviewFailures(signedIn, failed):
                finished(signedIn: signedIn, failed: failed, reviewing: true)
            case let .finished(signedIn, failed):
                finished(signedIn: signedIn, failed: failed)
            case let .error(message):
                errorState(message)
            }
        }
    }

    // MARK: - Steps

    private var discovery: some View {
        VStack(spacing: 0) {
            heroGlyph.padding(.bottom, 16)
            if let server {
                Text(.companionOfferSigninTitle(name, server.displayName))
                    .font(.siloTitle)
                    .multilineTextAlignment(.center)
                // Unauthenticated Bonjour: the name and state are the TV's
                // claim, checked against its code on the next step.
                Text(.companionOfferSigninBody(name))
                    .font(.siloCaption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                if !signInAccounts.isEmpty {
                    signInAccountChoice(server)
                }
                primaryButton(.commonSignIn) { setUp() }
                    .disabled(signInChoice == nil)
                    .padding(.top, 22)
            } else {
                Text(.companionSetUpTitle(name))
                    .font(.siloTitle)
                    .multilineTextAlignment(.center)
                Text(nearby?.isRoku == true
                     ? LocalizedStringResource.companionSetUpBodyRoku(name, UIDevice.current.model)
                     : .companionSetUpBody(name, UIDevice.current.model))
                    .font(.siloCaption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                primaryButton(.setupStepSetUp) { setUp() }.padding(.top, 22)
            }
            tertiaryButton(.companionNotNow) { dismiss() }.padding(.top, 4)
        }
        .task(id: server?.id) { await loadSignInAccounts() }
    }

    /// A single eligible account is named directly. Multiple logins require a choice.
    private func signInAccountChoice(_ server: ServerEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.companionSignInAsLead(name, server.displayName))
                .font(.siloCaption)
                .foregroundStyle(.secondary)
                // Long TV and server names wrap instead of truncating.
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            ForEach(signInAccounts) { option in
                accountRow(option, isOn: signInChoice == option.id, isActiveAccount: option.isInUse,
                           unavailable: nil) {
                    signInChoice = option.id
                }
            }
        }
        .padding(.top, 18)
    }

    @ViewBuilder private func accountPicker(_ sections: [CompanionServerSection], listScrolls: Bool) -> some View {
        let chooser = coordinator?.chooser ?? CompanionAccountChooser(isRoku: nearby?.isRoku == true, acceptsSeveralAccounts: nearby?.acceptsSeveralAccounts == true)
        let activeServerId = ServerRegistry.shared.activeServerId
        let count = chooser.sendingOrder(selection, in: sections, activeServerId: activeServerId).count
        let limitReached = sections.contains { section in
            section.accounts.contains {
                if case .limitReached = chooser.unavailable($0, in: selection) { return true }
                return false
            }
        }
        if let only = CompanionAccountChooser.onlyEligible(in: sections) {
            VStack(spacing: 0) {
                compactHeader(title: .companionSetUpTitle(name),
                              subtitle: .companionSignInAsLead(name, only.server.displayName))
                Text(verbatim: only.account.username ?? AppLanguage.string(.companionAccountUnnamed))
                    .font(.siloHeadline)
                sharingNote
                primaryButton(.commonSignIn) {
                    Task { await coordinator?.pushSelected([only.account.id]) }
                }.padding(.top, 18)
                cancelButton().padding(.top, 4)
            }
        } else {
            VStack(spacing: 0) {
                compactHeader(title: chooser.mode == .several ? LocalizedStringResource.companionChooseAccountsTitle : .companionChooseAccountTitle,
                              subtitle: .companionChooseServersBody(name))
                let list = VStack(alignment: .leading, spacing: 14) {
                    ForEach(sections) { section in
                        serverSection(section, chooser: chooser, activeServerId: activeServerId)
                    }
                }
                if listScrolls {
                    ScrollView { list }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(maxHeight: 420)
                } else {
                    list
                }
                if let note = Self.chooserNote(chooser, tvName: name, limitReached: limitReached) {
                    Text(note)
                        .font(.siloCaption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 10)
                }
                sharingNote
                primaryButton(Self.continueTitleResource(count: count)) {
                    let chosen = selection
                    Task { await coordinator?.pushSelected(chosen) }
                }
                .disabled(count == 0)
                .opacity(count == 0 ? 0.5 : 1)
                .padding(.top, 18)
                cancelButton().padding(.top, 4)
            }
        }
    }

    private var sharingNote: some View {
        Text(.siloSyncSharedAccountsHelp)
            .font(.siloCaption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 10)
    }

    private func serverSection(_ section: CompanionServerSection, chooser: CompanionAccountChooser,
                               activeServerId: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(Color.siloIconTile, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .foregroundStyle(.white)
                Text(section.server.displayName)
                    .font(.siloBody.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ForEach(section.accounts) { option in
                accountRow(
                    option,
                    isOn: selection.contains(option.id),
                    isActiveAccount: option.isInUse && section.server.id == activeServerId,
                    unavailable: chooser.unavailable(option, in: selection)
                ) {
                    selection = chooser.toggling(option, in: selection)
                }
            }
        }
    }

    /// One account: its initial, its name ("alex · this iPhone" for the
    /// account the phone uses), and a check. An account that must sign in
    /// again on this phone, or that the TV's limit leaves no room for, is
    /// shown but can't be ticked.
    private func accountRow(
        _ option: CompanionAccountOption,
        isOn: Bool,
        isActiveAccount: Bool,
        unavailable: CompanionAccountChooser.Unavailable?,
        action: @escaping () -> Void
    ) -> some View {
        let name = option.username ?? AppLanguage.string(.companionAccountUnnamed)
        return Button(action: action) {
            HStack(spacing: 12) {
                Text(String(name.prefix(1)).uppercased())
                    .font(.siloBody.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .background(Color.siloIconTile, in: Circle())
                    .foregroundStyle(.white)
                VStack(alignment: .leading, spacing: 2) {
                    Text(isActiveAccount ? AppLanguage.string(.companionAccountThisDevice(name, UIDevice.current.model)) : name)
                        .font(.siloBody)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if unavailable == .needsSignIn {
                        Text(.companionAccountSignInAgainOn(UIDevice.current.model))
                            .font(.siloCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isOn ? Color.siloOnSurface : Color.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                isOn ? Color.siloChromeSelectedFill : Color.siloChromeRestingFill,
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .opacity(unavailable == nil ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(unavailable != nil)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    /// "Continue — 3 accounts".
    static func continueTitle(count: Int) -> String {
        AppLanguage.string(continueTitleResource(count: count))
    }

    static func continueTitleResource(count: Int) -> LocalizedStringResource {
        count == 0 ? LocalizedStringResource.companionContinue : .companionContinueCount(count)
    }

    /// What the chooser can't do on this TV, under the list.
    static func chooserNote(_ chooser: CompanionAccountChooser, tvName: String, limitReached: Bool) -> String? {
        if limitReached, let limit = chooser.limit {
            return AppLanguage.string(.companionChooseLimitAccounts(tvName, limit))
        }
        switch chooser.mode {
        case .several: return nil
        case .onePerServer: return AppLanguage.string(.companionChooseOnePerServer(tvName))
        case .one: return AppLanguage.string(.companionChooseOne(tvName))
        }
    }

    /// The same content model as `TVApprovalCard`, the web `/activate` card
    /// and Android: the code, which server and account, what approving
    /// grants, and the warning.
    private func confirm(serverName: String, serverHost: String, accountName: String?,
                         code: String, step: String?) -> some View {
        VStack(spacing: 0) {
            if let step {
                Text(step)
                    .font(.siloCaption)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 4)
            }
            Text(.companionConfirmCheck(name))
                .font(.siloCaption)
                .foregroundStyle(.secondary)
            Text(DeviceUserCode.display(code))
                .font(.siloPIN)
                .privacySensitive()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.top, 8)
                .accessibilityLabel(Text(DeviceUserCode.spokenCharacters(code)).speechSpellsOutCharacters())
            Text(TVApprovalCard.signInLine(serverName: serverName, serverHost: serverHost, accountName: accountName))
                .font(.siloBody)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
            Text(TVApprovalCard.profilesLine)
                .font(.siloCaption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            Text(TVApprovalCard.onlyApproveInFrontLine)
                .font(.siloCaption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
            primaryButton(.companionConfirmYes) { Task { await coordinator?.confirmMatch() } }
                .padding(.top, 22)
            tertiaryButton(.companionConfirmDoesntMatch) { Task { await coordinator?.declineMatch() } }
                .padding(.top, 4)
        }
    }

    private func finished(signedIn: [String], failed: [CompanionPairingCoordinator.FailedServer],
                          reviewing: Bool = false) -> some View {
        VStack(spacing: 0) {
            let complete = signedIn.isEmpty == false && failed.isEmpty
            Image(systemName: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(complete ? Color.green : Color.yellow)
                .padding(.bottom, 12)
            Text(signedIn.isEmpty
                ? (server == nil ? LocalizedStringResource.companionFailedHeadlineSetup : .companionFailedHeadline)
                : (server == nil
                    ? (failed.isEmpty ? .companionSetUpDone(name) : .companionSetUpDonePartial(name))
                    : .companionSigninDoneTitle(name)))
                .font(.siloHeadline)
                .multilineTextAlignment(.center)
            ForEach(signedIn.indices, id: \.self) { index in
                HStack(spacing: 12) {
                    Text(verbatim: signedIn[index])
                        .font(.siloBody)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Label(.siloSyncTvConnected, systemImage: "checkmark.circle.fill")
                        .font(.siloCaption)
                        .foregroundStyle(.green)
                }
                .multilineTextAlignment(.leading)
                .accessibilityElement(children: .combine)
                .padding(.top, 12)
            }
            ForEach(failed.indices, id: \.self) { index in
                let failure = failed[index]
                HStack(spacing: 12) {
                    Text(verbatim: failure.summary)
                        .font(.siloCaption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if reviewing, failure.retry != nil {
                        Button(.commonRetry) { Task { await coordinator?.retry(failure) } }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(Text(.commonRetry) + Text(verbatim: " · " + failure.name))
                    }
                }
                .multilineTextAlignment(.leading)
                .padding(.top, 12)
            }
            if coordinator?.missingInbox == true {
                Label(.siloSyncTvInvitationsUnavailable, systemImage: "exclamationmark.triangle")
                    .font(.siloCaption)
                    .padding(.top, 12)
            } else if coordinator?.invitationsReady == true, coordinator?.isAppleTV == true {
                Text(.siloSyncTvInvitationsHelp)
                    .font(.siloCaption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
            }
            if reviewing {
                primaryButton(.commonDone) {
                    finishingReview = true
                    Task { await coordinator?.finishReview() }
                }.padding(.top, 22)
            } else if signedIn.isEmpty {
                if nearby != nil { primaryButton(.companionTryAgain) { retry() }.padding(.top, 22) }
                tertiaryButton(.companionClose) { dismiss() }.padding(.top, 4)
            } else {
                primaryButton(.commonDone) { dismiss() }.padding(.top, 22)
            }
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 0) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.yellow)
                .padding(.bottom, 12)
            Text(message)
                .font(.siloBody)
                .multilineTextAlignment(.center)
            if nearby != nil { primaryButton(.companionTryAgain) { retry() }.padding(.top, 22) }
            tertiaryButton(.companionClose) { dismiss() }.padding(.top, 4)
        }
    }

    // MARK: - Header & building blocks

    private var heroGlyph: some View {
        Image(systemName: "tv")
            .font(.system(size: 56))
            .foregroundStyle(.primary)
            .frame(width: 104, height: 104)
    }

    private func compactHeader(title: LocalizedStringResource, subtitle: LocalizedStringResource) -> some View {
        HStack(spacing: 12) {
            Image(systemName: coordinator?.isSharedTablet == true ? "ipad" : "tv")
                .font(.system(size: 22)).frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.siloHeadline)
                Text(subtitle).font(.siloCaption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.bottom, 14)
    }

    private func progressStep(title: LocalizedStringResource, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Text(title).font(.siloHeadline)
            Text(subtitle)
                .font(.siloCaption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            ProgressView().padding(.top, 4)
            // Every non-terminal step needs an exit: without one, a wedged TV
            // leaves the user trapped behind the scrim (which stops dismissing
            // once the flow starts).
            cancelButton().padding(.top, 10)
        }
        .padding(.vertical, 8)
    }

    private func primaryButton(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.siloHeadline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .pairingPrimaryButton()
    }

    private func tertiaryButton(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.siloBody).frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.siloSecondaryText)
    }

    private func cancelButton() -> some View {
        // `dismiss()` cancels the coordinator.
        tertiaryButton(.commonCancel) { dismiss() }
    }

    // MARK: - Actions

    private func setUp() {
        guard let tv = nearby else { return }
        started = true
        startupTask?.cancel()
        startupTask = Task {
            let account = server == nil ? nil : signInAccounts.first { $0.id == signInChoice }
            let coordinator = await CompanionPairingCoordinator.connect(to: tv, server: server, account: account)
            guard !Task.isCancelled else {
                await coordinator.cancel()
                return
            }
            self.coordinator = coordinator
        }
    }

    /// Start the flow over with a fresh session against the same TV. Server
    /// selection is intentionally kept.
    private func retry() {
        Task { [coordinator] in await coordinator?.cancel() }
        coordinator = nil
        selection = []
        seededSelection = false
        finishingReview = false
        setUp()
    }

    private func dismiss() {
        startupTask?.cancel()
        startupTask = nil
        Task { [coordinator] in await coordinator?.cancel() }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.9)) {
            appeared = false
        } completion: {
            onDismiss()
        }
    }

    /// Only the accounts that can approve on the requested server.
    private func loadSignInAccounts() async {
        guard let server else { return }
        let options = await CompanionPairingCoordinator.accountOptions(on: server).filter { !$0.needsSignIn }
        guard !Task.isCancelled else { return }
        signInAccounts = options
        if signInChoice == nil || !options.contains(where: { $0.id == signInChoice }) {
            signInChoice = options.count == 1 ? options.first?.id : nil
        }
    }
}

extension View {
    /// Large white-filled button with dark text, like the app's other
    /// primary buttons. Shared by the pairing and TV approval cards.
    func pairingPrimaryButton() -> some View {
        self
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.siloOnSurface)
            .foregroundStyle(Color.siloBackground)
    }
}
#endif
