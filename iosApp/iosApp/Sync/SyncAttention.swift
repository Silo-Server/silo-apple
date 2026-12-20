#if !os(tvOS)
import SwiftUI

/// One piece of work Sync still owes. The hub lists them together so nobody
/// has to look for them on the screen where each began.
struct SyncAttentionItem: Identifiable {
    let id: String
    let title: LocalizedStringResource
    var subject: String?
    var note: LocalizedStringResource?
    let systemImage: String
    /// The specific departure that waits for the main profile PIN.
    var pinScope: String? = nil
}

extension SyncStore {
    var pendingAppRemovals: [String] {
        guard let state = vault, let work = try? SyncPage.pending(state) else { return [] }
        return work.filter { $0["kind"] as? String == "app" }.map { row in
            ["account", "server", "name"].compactMap { row[$0] as? String }.joined(separator: " · ")
        }
    }

    /// Everything one reconcile can retry, in the order a person should read it.
    var attention: [SyncAttentionItem] {
        var items = [SyncAttentionItem]()
        if vault?.uncertainDelete != nil {
            items.append(.init(id: "delete", title: .siloSyncDeleteUncertain, systemImage: "exclamationmark.triangle"))
        }
        if hasUnpublishedChanges {
            items.append(.init(id: "changes", title: .siloSyncPendingChanges, systemImage: "arrow.triangle.2.circlepath"))
        }
        if !pendingNotices.isEmpty {
            items.append(.init(id: "notices", title: .siloSyncPendingTV, systemImage: "tv"))
        }
        for account in pendingSignOuts {
            let scope = departureRequiringPIN(account)
            items.append(.init(id: "sign-out/" + account.id, title: .siloSyncSignOutPending, subject: account.displayLabel,
                               note: scope == nil && needsServerCleanup(account) ? .siloSyncManualCleanup : nil,
                               systemImage: "person.crop.circle.badge.clock", pinScope: scope))
        }
        for tv in pendingTVRemovals {
            items.append(.init(id: "tv/" + tv.id, title: .siloSyncRemovalPending, subject: tv.name,
                               note: legacyReviewNeeded(tv.id) ? .siloSyncManualCleanup : nil, systemImage: "tv"))
        }
        for account in pendingDeviceAccounts {
            items.append(.init(id: "device/" + account.id, title: .siloSyncRemovalPending, subject: account.displayLabel,
                               systemImage: "desktopcomputer"))
        }
        for (index, app) in pendingAppRemovals.enumerated() {
            items.append(.init(id: "app/\(index)", title: .siloSyncRemovalPending, subject: app, systemImage: "app.badge"))
        }
        return items
    }
}

struct SyncAttentionSection: View {
    let store: SyncStore
    let retry: () -> Void
    @State private var pinFor: SyncAttentionItem?
    @State private var pin = ""

    var body: some View {
        let items = store.attention
        if !items.isEmpty {
            Section(.siloSyncAttention) {
                ForEach(items) { item in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                            if let subject = item.subject {
                                Text(verbatim: subject).foregroundStyle(.secondary)
                            }
                            if let note = item.note {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: { Image(systemName: item.systemImage) }
                    if item.pinScope != nil {
                        Button(.pinPrompt) { pin = ""; pinFor = item }
                            .disabled(store.busy)
                    }
                }
                Button(.commonTryAgain, action: retry)
            }
            .alert(.pinPrompt, isPresented: Binding(get: { pinFor != nil }, set: { if !$0 { pinFor = nil } }),
                   presenting: pinFor) { item in
                SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button(.commonTryAgain) { submit(item) }
                Button(.commonCancel, role: .cancel) { pin = "" }
            } message: { item in
                if let subject = item.subject { Text(verbatim: subject) }
            }
            .onDisappear { pin = ""; pinFor = nil }
        }
    }

    /// The PIN leaves this view only as an argument of this one retry.
    private func submit(_ item: SyncAttentionItem) {
        let entered = pin
        pin = ""
        guard let scope = item.pinScope, !entered.isEmpty else { return }
        Task {
            await store.run {
                do {
                    try await store.retryDeparture(scope: scope, pin: entered)
                } catch SyncFailure.profilePINRequired {
                    pinFor = item
                    throw CancellationError()
                }
            }
        }
    }
}
#endif
