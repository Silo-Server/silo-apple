#if os(iOS)
import SwiftUI

extension SyncTVInboxes {
    var canUpdateTablet: Bool {
        hasPendingWork || slots.contains { $0.closed != true }
    }
}

struct SyncTabletInboxLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @State private var inboxes = SyncTVInboxes.shared

    func body(content: Content) -> some View {
        let active = UIDevice.current.userInterfaceIdiom == .pad && phase == .active
        content
            .task(id: active) { if active { await inboxes.refresh() } }
            .task(id: active && inboxes.hasPendingWork) {
                if active { await inboxes.retryPending() }
            }
    }
}

struct SyncSharedTablet: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @State private var inboxes = SyncTVInboxes.shared

    /// Initial shared setup must never open or import a personal list.
    /// Existing shared sessions can still receive invitations or renew.
    static func canStart(store: SyncStore) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && store.canReceiveDevice &&
            !store.hasPrivateData && !SyncPlatformTransfer.available
    }

    var body: some View {
        let canStart = Self.canStart(store: .shared)
        if UIDevice.current.userInterfaceIdiom == .pad && (canStart || !inboxes.slots.isEmpty || inboxes.failed) {
            Section(.siloSyncInbox) {
                if canStart {
                    NavigationLink {
                        SyncTabletReceiver(router: router) { dismiss() }
                    } label: { Label(.siloSyncSharedTablet, systemImage: "ipad") }
                    Text(.siloSyncSharedTabletHelp).foregroundStyle(.secondary)
                }
                if inboxes.failed || inboxes.slots.contains(where: { $0.closed == true && !$0.sessions.isEmpty }) {
                    Label(.siloSyncTvInvitationsUnavailable, systemImage: "exclamationmark.triangle")
                }
                if inboxes.canUpdateTablet {
                    Button(.siloSyncUpdate) { Task { await inboxes.refresh() } }
                }
                if inboxes.offerEnded { Text(.siloSyncTvInviteRetry) }
                ForEach(inboxes.removals, id: \.self) { name in
                    Label { Text(verbatim: name) + Text(verbatim: " · ") + Text(.siloSyncTvRemoved) }
                        icon: { Image(systemName: "person.crop.circle.badge.minus") }
                }
                ForEach(inboxes.slots.filter { $0.closed != true }) { slot in
                    ForEach(slot.offers) { offer in
                        VStack(alignment: .leading) {
                            Text(verbatim: offer.label)
                            Text(verbatim: offer.endpoint).foregroundStyle(.secondary)
                        }
                        Button(.siloSyncAccept) { Task { await inboxes.decide(slot.id, offer: offer, accept: true) } }
                        Button(.siloSyncDecline, role: .destructive) { Task { await inboxes.decide(slot.id, offer: offer, accept: false) } }
                    }
                }
            }
            .disabled(inboxes.working)
        }
    }
}

/// Every account write can activate another server. Keep the presenting
/// route until the phone has finished the batch and the reader is saved.
@MainActor
final class SyncTabletSetup {
    private var router: AppRouter?

    init(router: AppRouter) {
        self.router = router
        router.isReceivingCompanionSetup = true
    }

    func end() {
        router?.isReceivingCompanionSetup = false
        router = nil
    }

    func finish(_ pairing: ReceiverPairingCoordinator, allowPending: Bool = false) -> Bool {
        guard let router, case .completed = pairing.state,
              allowPending || !pairing.needsCompletionReview else { return false }
        let chooseAccount: Bool
        switch PairingSessionEnd(committed: pairing.committedAccounts) {
        case .nothingSignedIn: return false
        case .openPicker: chooseAccount = false
        case .changeAccount: chooseAccount = true
        }
        router.skipsSingleProfilePicker = !chooseAccount
        router.pickerRequestedByPerson = chooseAccount
        router.showProfileSelection(choosingAccountFirst: chooseAccount)
        end()
        return true
    }
}

/// This route advertises the TV intent. The personal list receiver uses
/// a separate QR session and a different handshake.
struct SyncTabletReceiver: View {
    private let renewal: TVPairingRenewal?
    private let router: AppRouter
    private let closeSettings: () -> Void
    @State private var setup: SyncTabletSetup?

    init(router: AppRouter, closeSettings: @escaping () -> Void) {
        self.router = router
        self.closeSettings = closeSettings
        renewal = nil
    }

    init(renewal: TVPairingRenewal, renewalRouter: AppRouter) {
        self.renewal = renewal
        router = renewalRouter
        closeSettings = {}
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var coordinator = ReceiverPairingCoordinator()
    @State private var code: String?
    @State private var problem: LocalizedStringResource?
    @State private var attempt = 0
    @State private var closing = false

    var body: some View {
        VStack(spacing: 18) {
            if let problem {
                Text(problem)
                Button(.commonTryAgain) { attempt += 1 }
            } else { content }
        }
        .padding()
        .disabled(closing)
        .syncScrollIfNeeded()
        .navigationTitle(.siloSyncSharedTablet)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .interactiveDismissDisabled(!coordinator.committedAccounts.isEmpty || closing)
        .task(id: attempt) { await receive() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                if case .completed = coordinator.state {
                    EmptyView()
                } else {
                    Button(coordinator.committedAccounts.isEmpty ? LocalizedStringResource.commonCancel : .commonDone,
                           action: close)
                        .disabled(closing)
                }
            }
        }
        .onAppear { setup = SyncTabletSetup(router: router) }
        .onDisappear {
            setup?.end()
            setup = nil
            Task { [coordinator] in await coordinator.cancel() }
        }
        .onChange(of: phase) { _, value in
            if value == .background { close() }
        }
    }

    // An exit can arrive just as a credential write commits. Wait for
    // that boundary and open any accounts that actually signed in.
    private func close() {
        guard !closing else { return }
        closing = true
        Task { [coordinator] in
            await coordinator.cancel()
            if setup?.finish(coordinator, allowPending: true) == true { closeSettings() }
            else if renewal != nil { router.leaveSignIn() }
            else { dismiss() }
        }
    }

    @ViewBuilder private var content: some View {
        switch coordinator.state {
        case .idle:
            Text(.siloSyncSharedTabletHelp)
            if let code { QRCodeView(content: code).padding(16).background(.white).privacySensitive() }
            else { ProgressView() }
        case .linked: ProgressView(.siloSyncTvAccountSelection)
        case .preparingCode, .reaching: ProgressView()
        case .consentRequested(let server, let account):
            Text(.siloSyncAllowTablet).font(.headline)
            Text(verbatim: SyncAccount.label(username: account, server: server))
            if let value = coordinator.proposedStore, value != SyncServices.selected.store {
                Text(.siloSyncUseTVStore)
                Text(verbatim: value)
            }
            if coordinator.replacing { Text(.siloSyncReplaceTVSession) }
            Button(.tvPairingAllow) { coordinator.allowPendingServer() }.buttonStyle(.borderedProminent)
            Button(.companionDeny, role: .destructive) { Task { await coordinator.denyPendingServer() } }
        case .awaitingApproval(let server, let account, let code, _, let automatic):
            Text(verbatim: SyncAccount.label(username: account, server: server))
            if !automatic {
                Text(.siloSyncSharedCompare)
                Text(verbatim: DeviceUserCode.display(code)).font(.title.monospaced())
                    .accessibilityLabel(Text(DeviceUserCode.spokenCharacters(code)).speechSpellsOutCharacters())
                    .privacySensitive()
            }
            ProgressView()
        case .unreachable(let server, let help, let alternate):
            Text(verbatim: server)
            Text(verbatim: help)
            if let alternate {
                Button { coordinator.useAlternateAddress() } label: { Text(verbatim: alternate.url) }
            }
            Button(.commonTryAgain) { coordinator.retryPushedAddress() }
        case .signedIn: Label(.siloSyncAccountAdded, systemImage: "checkmark")
        case .completed(let names):
            ForEach(Array(names.enumerated()), id: \.offset) { _, name in Text(verbatim: name) }
            Label(.siloSyncTvConnected, systemImage: "checkmark.circle")
            if coordinator.registrationPending {
                Text(.siloSyncStorageError)
                Button(.commonTryAgain) {
                    coordinator.retryRegistration()
                    if setup?.finish(coordinator) == true { closeSettings() }
                }
            }
            if coordinator.invitationsUnavailable {
                Label(.siloSyncTvInvitationsUnavailable, systemImage: "exclamationmark.triangle")
            }
            Button(.commonDone) {
                if setup?.finish(coordinator, allowPending: true) == true { closeSettings() }
            }
        case .failed(let name, _, let help):
            Text(verbatim: name)
            if let help { Text(verbatim: help) } else { Text(.siloSyncError) }
            // A later server can fail while the phone is still registering
            // earlier successes. Let it finish before replacing the receiver.
            if coordinator.awaitingPhoneAfterFailure {
                ProgressView(.siloSyncTvRetryOnPhone)
            } else if coordinator.committedAccounts.isEmpty {
                Button(.commonTryAgain) { attempt += 1 }
            } else { ProgressView() }
        }
    }

    private func receive() async {
        problem = nil
        code = nil
        guard renewal != nil || SyncSharedTablet.canStart(store: .shared) else {
            problem = .siloSyncError
            return
        }
        let pairing = ReceiverPairingCoordinator()
        pairing.requiredServer = renewal?.owner.server
        pairing.renewal = renewal
        coordinator = pairing
        do {
            let relay = try SyncRelay()
            code = try await relay.start()
            guard !Task.isCancelled, !closing, coordinator === pairing else { return }
            let nonce = try await relay.acceptSelection()
            guard !Task.isCancelled, !closing, coordinator === pairing else { return }
            code = nil
            let channel = SyncLANReceiver(relay: relay, nonce: nonce)
            await pairing.run(session: channel, stream: channel.stream, sealed: true)
            guard !Task.isCancelled, !closing, coordinator === pairing else { return }
            if pairing.state == .idle { problem = .siloSyncPairExpired }
            if setup?.finish(pairing) == true { closeSettings() }
        } catch {
            if !Task.isCancelled { problem = SyncSettings.error(error as? SyncFailure) }
        }
    }
}
#endif
