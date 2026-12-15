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
            items.append(.init(id: "sign-out/" + account.id, title: .siloSyncSignOutPending, subject: account.displayLabel,
                               note: needsServerCleanup(account) ? .siloSyncManualCleanup : nil,
                               systemImage: "person.crop.circle.badge.clock"))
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
                }
                Button(.commonTryAgain, action: retry)
            }
        }
    }
}
#endif
