#if os(iOS)
import SwiftUI

struct SyncTVPairSection: View {
    let store: SyncStore
    @Binding var pairing: String
    @State private var selected = Set<String>()
    @State private var showingApproval = false
    @State private var approval: SyncTVApproval?
    @State private var continuation: CheckedContinuation<Bool, Never>?
    @State private var task: Task<Void, Never>?
    @State private var results = [String: Bool]()
    @State private var missingInbox = false

    var body: some View {
        Section(.siloSyncPairTV) {
            TextField(AppLanguage.string(.siloSyncPairCode), text: $pairing)
                .autocorrectionDisabled().textInputAutocapitalization(.never).privacySensitive()
                .disabled(task != nil)
            ForEach(store.verifiedAccounts) { account in
                Button {
                    if !selected.insert(account.id).inserted { selected.remove(account.id) }
                } label: {
                    HStack {
                        Image(systemName: selected.contains(account.id) ? "checkmark.circle.fill" : "circle")
                        Text(verbatim: account.displayLabel)
                        Spacer()
                        if let success = results[account.id] {
                            Image(systemName: success ? "checkmark" : "exclamationmark.triangle")
                                .accessibilityLabel(Text(success ? LocalizedStringResource.siloSyncPairDone : .siloSyncError))
                        }
                    }
                }
                .disabled(task != nil)
                .accessibilityAddTraits(selected.contains(account.id) ? .isSelected : [])
            }
            if task != nil {
                ProgressView()
                Button(.commonCancel, role: .cancel) { stop() }
            } else {
                Button(.siloSyncPairTV) { start() }
                    .disabled(store.busy || pairing.isEmpty || selected.isEmpty)
            }
            if missingInbox { Text(.siloSyncTvInboxPending) }
        }
        .alert(.siloSyncPairTV, isPresented: $showingApproval,
               presenting: approval) { _ in
            Button(.companionConfirmYes) { answer(true) }
            Button(.companionConfirmDoesntMatch, role: .cancel) { answer(false) }
        } message: { review in
            Text(.siloSyncTvCompare) + Text(verbatim: "\n\(review.name) · \(review.platform)\n\(review.tvID)\n\(review.account)\n\(review.code)")
        }
        .onDisappear { stop() }
    }

    private func answer(_ confirmed: Bool) {
        let current = continuation
        continuation = nil
        showingApproval = false
        approval = nil
        current?.resume(returning: confirmed)
    }

    private func stop() {
        task?.cancel()
        answer(false)
    }

    private func start() {
        let choices = store.verifiedAccounts.filter { selected.contains($0.id) }
        results = [:]
        missingInbox = false
        task = Task {
            defer { task = nil }
            await store.run {
                let ready = try await store.setupTV(link: pairing, accounts: choices) { review in
                    guard !Task.isCancelled else { return false }
                    return await withCheckedContinuation {
                        continuation = $0
                        approval = review
                        showingApproval = true
                    }
                } result: { account, success in results[account.id] = success }
                missingInbox = !ready
                pairing = ""
            }
        }
    }
}

struct SyncTVInviteMenu: View {
    let store: SyncStore
    let account: SyncAccount
    @State private var selected: SyncPairedTV?
    @State private var pin = ""

    var body: some View {
        Menu(.siloSyncInviteTV) {
            ForEach(store.pairedTVs) { tv in
                Button { invite(tv) } label: { Text(verbatim: tv.name) }
            }
        }
        .disabled(store.busy)
        .alert(.siloSyncRequestPIN, isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }),
               presenting: selected) { tv in
            SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin).keyboardType(.numberPad)
            Button(.siloSyncInviteTV) { invite(tv, entered: pin) }
            Button(.commonCancel, role: .cancel) { pin = "" }
        }
    }

    private func invite(_ tv: SyncPairedTV, entered: String = "") {
        pin = ""
        Task {
            await store.run {
                do { try await store.invite(tv, account: account, pin: entered) }
                catch SyncFailure.profilePINRequired { selected = tv; throw CancellationError() }
            }
        }
    }
}
#endif
