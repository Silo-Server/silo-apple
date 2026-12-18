#if !os(tvOS)
import SwiftUI

/// The same recovery methods appear after enrollment and in Settings.
struct SyncBackupView: View {
    let store: SyncStore
    var addPasskey: (@MainActor () async throws -> Void)? = nil
    var hasUnresolvedIssues = false
    var onDone: (() -> Void)? = nil

    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(AppRouter.self) private var router: AppRouter?
    @State private var showingProfiles = false

    var body: some View {
        if onDone != nil {
            Section {
                Label(.siloSyncBackupOn, systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                if hasUnresolvedIssues {
                    Label(.siloSyncAttention, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                if store.recoveryNeedsAttention {
                    Text(.siloSyncBackupIntro).font(.title2.bold())
                    Text(.siloSyncBackupChoice).foregroundStyle(.secondary)
                }
            }
        }
        Section {
            if onDone != nil && (!store.hasPasskey || store.busy) {
                SyncPasskeyRegistration(store: store, addPasskey: addPasskey)
            } else {
                NavigationLink(value: SyncRoute.passkeys) {
                    LabeledContent {
                        if onDone != nil { Text(.siloSyncManagePasskeys) }
                        else if store.hasPasskey { Text(LocaleFormat.integer(store.registeredPasskeys.count, locale: locale)) }
                        else { Text(.commonSave) }
                    } label: {
                        Label(onDone == nil ? .siloSyncPasskeys : .siloSyncPasskeySaved,
                              systemImage: "person.badge.key")
                    }
                }
            }
            if store.hasUnboundAdminPasskeys || store.passkeyApprovalIncomplete {
                Label(.siloSyncPasskeyApprovalIncomplete, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            NavigationLink(value: SyncRoute.kit) {
                HStack {
                    if store.vault?.pendingRecovery != nil {
                        Label(.siloSyncRecoveryKit, systemImage: "clock")
                    } else {
                        Label(store.hasRecovery ? .siloSyncKitSaved : .siloSyncSaveKit,
                              systemImage: store.hasRecovery ? "checkmark.circle.fill" : "doc.badge.plus")
                    }
                    Spacer()
                    if store.vault?.pendingRecovery == nil, let date = store.recoveryDate {
                        Text(date, style: .date).foregroundStyle(.secondary)
                    }
                }
            }
            if let pending = store.vault?.pendingRecovery {
                Text(pending.explanation)
            }
            if store.busy { ProgressView() }
        } header: {
            if onDone == nil { Text(.siloSyncBackupSection) }
        }
        .disabled(store.busy)
        .onChange(of: phase) { _, phase in
            if phase == .background {
                showingProfiles = false
                store.recoveryCode = nil
            }
        }
        if let onDone {
            Section {
                if router != nil, SyncProfileSuggestion.candidate(in: store.verifiedAccounts) != nil {
                    Button(.siloSyncProfileReview, systemImage: "person.2") { showingProfiles = true }
                        .sheet(isPresented: $showingProfiles) {
                            if let router { SyncSettings(destination: .profiles).environment(router) }
                        }
                }
                if store.recoveryNeedsAttention {
                    Button(.siloSyncRemindLater) {
                        do {
                            try store.dismissBackupReminder()
                            onDone()
                        } catch { store.failure = .storage }
                    }
                } else {
                    Button(action: onDone) {
                        Text(.commonDone).font(.headline).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(store.busy)
        }
    }
}

// Enrollment and the reminder have their own stacks. Install destinations on
// the form itself so a row scrolling out of view cannot dismiss a manager.
extension View {
    func syncBackupDestinations(store: SyncStore) -> some View {
        navigationDestination(for: SyncRoute.self) { route in
            switch route {
            case .passkeys: SyncPasskeyManager(store: store)
            case .kit: SyncKitManager(store: store)
            default: EmptyView()
            }
        }
    }
}

struct SyncBackupReminderView: View {
    let store: SyncStore
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var unlocked = false

    var body: some View {
        NavigationStack {
            Form {
                if unlocked {
                    SyncBackupView(store: store, onDone: { dismiss() })
                } else {
                    ProgressView()
                }
            }
            .formStyle(.grouped)
            .syncBackupDestinations(store: store)
            .navigationTitle(.siloSyncTitle)
            .privacySensitive()
        }
        .interactiveDismissDisabled(store.busy)
        .task {
            guard store.backupReminderDue else { dismiss(); return }
            await store.runWhenIdle {
                try await store.refreshIfAvailable()
                guard store.backupReminderDue else { return }
                try store.dismissBackupReminder()
                try await SyncAuthPolicy.unlock(locale: locale)
                try Task.checkCancellation()
                guard store.recoveryNeedsAttention else { return }
                unlocked = true
            }
            if !unlocked { dismiss() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { unlocked = false; dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
#endif
