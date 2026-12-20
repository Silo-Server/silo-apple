#if !os(tvOS)
import SwiftUI

struct SyncPasskeyRegistration: View {
    let store: SyncStore
    var addPasskey: (@MainActor () async throws -> Void)? = nil
    var created: ((SyncPasskeyEntry) -> Void)?
    @State private var approvalPIN = SyncPasskeyPINPrompt()
    @State private var choosing = false
    @State private var problem: LocalizedStringResource?
    @State private var needsHelp = false
    @State private var running: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let adding = store.hasPasskey
        let blocked = store.busy || store.backupAtCapacity || store.vault?.pendingRecovery != nil
        Button {
            if adding { choosing = true }
            else { register(securityKey: false) }
        } label: {
            Label(adding ? .siloSyncAddAnotherPasskey : .siloSyncSavePasskey, systemImage: "person.badge.key")
                .font(.headline).frame(maxWidth: .infinity, minHeight: 28)
        }
        .siloPrimaryButton()
        .controlSize(.large)
        .disabled(blocked)
        .syncPasskeyPINPrompt(approvalPIN)
        .confirmationDialog(.siloSyncAddAnotherPasskey, isPresented: $choosing, titleVisibility: .visible) {
            Button(.siloSyncPasswordManager) { register(securityKey: false) }
            if SyncPasskeys.supportsSecurityKeys {
                Button(.siloSyncUseSecurityKey) { register(securityKey: true) }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { Text(.siloSyncPasskeyBackupHint) }
        .onChange(of: phase) { _, phase in
            if phase == .background { running?.cancel(); choosing = false }
        }
        if !adding && SyncPasskeys.supportsSecurityKeys {
            Button(.siloSyncUseSecurityKey, systemImage: "key.fill") { register(securityKey: true) }
                .disabled(blocked)
        }
        if store.backupAtCapacity { Text(.siloSyncPasskeyLimit).foregroundStyle(.secondary) }
        if let problem { Text(problem).foregroundStyle(.orange) }
        if needsHelp {
            DisclosureGroup(.siloSyncPasskeySettings) {
                #if os(iOS)
                Label(.siloSyncPasskeySettingsPhone, systemImage: "gearshape")
                #else
                Label(.siloSyncPasskeySettingsMac, systemImage: "gearshape")
                #endif
                Label(.siloSyncPasskeySettingsCloud, systemImage: "icloud")
            }
        }
    }

    private func register(securityKey: Bool) {
        guard !store.busy else { return }
        problem = nil
        needsHelp = false
        let previous = Set(store.registeredPasskeys.map(\.id))
        running = Task {
            await store.run {
                do {
                    try await approvalPIN.perform {
                        if let addPasskey, !securityKey { try await addPasskey() }
                        else { try await store.addPasskey(securityKey: securityKey) }
                    }
                    let added = store.registeredPasskeys.filter { !previous.contains($0.id) }
                    if added.count == 1, let entry = added.first { created?(entry) }
                } catch is CancellationError { return }
                catch SyncPasskeyIssue.duplicate { problem = .siloSyncPasskeyDuplicate }
                catch SyncPasskeyIssue.capacity { problem = .siloSyncPasskeyLimit }
                catch SyncPasskeyIssue.uncertain { problem = .siloSyncPasskeyRefresh }
                catch SyncFailure.unsupported {
                    problem = .siloSyncPasskeyUnsupported
                    needsHelp = true
                } catch SyncFailure.changed { problem = .siloSyncReviewAgain }
                catch SyncFailure.rateLimited(let date) { problem = SyncSettings.error(.rateLimited(until: date)) }
                catch { problem = .siloSyncPasskeyRefresh; needsHelp = true }
            }
        }
    }
}

struct SyncPasskeyManager: View {
    let store: SyncStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var selected: String?
    @State private var showingKit = false
    @State private var removed = false

    var body: some View {
        Form {
            if !store.pendingPasskeyRemovals.isEmpty {
                Section {
                    Text(.siloSyncPasskeyRemovalFailed).foregroundStyle(.orange)
                    ForEach(store.pendingPasskeyRemovals) { Text(verbatim: $0.displayLabel) }
                }
            } else if removed { Text(.siloSyncPasskeyRemoved) }
            if store.hasUnboundAdminPasskeys || store.passkeyApprovalIncomplete { Text(.siloSyncPasskeyApprovalIncomplete) }
            Section {
                ForEach(store.registeredPasskeys) { entry in
                    Button { selected = entry.id } label: {
                        LabeledContent {
                            if store.needsPasskeyApproval(entry.id) {
                                Label(.siloSyncVerifyPasskey, systemImage: "exclamationmark.triangle")
                            } else {
                                Text(entry.verified ? .siloSyncPasskeyVerified : .siloSyncPasskeySavedStatus)
                            }
                        } label: { SyncPasskeyName(entry: entry) }
                    }
                }
            } footer: {
                if store.hasPasskey { Text(.siloSyncPasskeyBackupHint) }
            }
            Section {
                SyncPasskeyRegistration(store: store, created: { entry in
                    removed = false
                    selected = entry.id
                })
                Button(store.hasRecovery ? .siloSyncRecoveryKit : .siloSyncSaveKit, systemImage: "doc") {
                    showingKit = true
                }
                if store.busy { ProgressView() }
            }
        }
        .formStyle(.grouped)
        .disabled(store.busy)
        .navigationTitle(.siloSyncPasskeys)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button(.commonDone) { dismiss() }.disabled(store.busy) }
        }
        .navigationDestination(item: $selected) { id in
            if let entry = store.registeredPasskeys.first(where: { $0.id == id }) {
                SyncPasskeyDetail(store: store, entry: entry, showKit: { showingKit = true }) {
                    removed = true
                    selected = nil
                }
            } else { Text(.siloSyncReviewAgain) }
        }
        .navigationBarBackButtonHidden(true)
        .privacySensitive()
        .interactiveDismissDisabled(store.busy)
        .sheet(isPresented: $showingKit) { NavigationStack { SyncKitManager(store: store) } }
        .onChange(of: phase) { _, phase in
            if phase == .background { showingKit = false; dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }
}

private struct SyncPasskeyName: View {
    let entry: SyncPasskeyEntry
    @Environment(\.locale) private var locale

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: entry.name).font(.headline)
                if let date = entry.addedAt {
                    Text(.siloSyncPasskeyAdded(date.formatted(.dateTime.year().month().day().hour().minute().locale(locale))))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: entry.securityKey == true ? "key.fill" : "person.badge.key")
        }
    }
}

private struct SyncPasskeyDetail: View {
    let store: SyncStore
    let entry: SyncPasskeyEntry
    let showKit: () -> Void
    let removed: () -> Void
    @State private var nickname = ""
    @State private var approvalPIN = SyncPasskeyPINPrompt()
    @State private var issue: LocalizedStringResource?
    @State private var review: SyncBackupReview?
    @State private var running: Task<Void, Never>?
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase

    private var editableName: String { SyncDevicePeer.display(nickname) }
    private var nicknameInUse: Bool {
        store.registeredPasskeys.contains { $0.id != entry.id && $0.name == editableName }
    }

    var body: some View {
        Form {
            Section {
                SyncPasskeyName(entry: entry)
                if let date = entry.note.verifiedAt {
                    Label(.siloSyncPasskeyVerifiedOn(date.formatted(.dateTime.year().month().day().hour().minute().locale(locale))),
                          systemImage: "checkmark.shield.fill")
                } else {
                    Label(.siloSyncPasskeySaved, systemImage: "checkmark.circle")
                }
                if store.needsPasskeyApproval(entry.id) { Text(.siloSyncPasskeyApprovalIncomplete) }
                if let issue { Text(issue).foregroundStyle(.orange) }
                if store.busy { ProgressView() }
            }
            Section {
                TextField(AppLanguage.string(.siloSyncPasskeyRename), text: $nickname)
                    .autocorrectionDisabled()
                Button(.commonSave) {
                    do {
                        try store.renamePasskey(entry, to: editableName)
                        issue = nil
                    } catch { issue = .siloSyncReviewAgain }
                }.disabled(editableName.isEmpty || editableName == entry.name || nicknameInUse)
            } footer: { Text(.siloSyncPasskeyLocalName) }
            Section {
                if entry.securityKey != true {
                    Button(.siloSyncVerifyPasskey) { verify(securityKey: false) }
                }
                if entry.securityKey != false && SyncPasskeys.supportsSecurityKeys {
                    Button(.siloSyncUseSecurityKey) { verify(securityKey: true) }
                } else if entry.securityKey == true {
                    Text(.siloSyncPasskeyUnsupported)
                }
            } footer: { Text(.siloSyncVerifyPasskeyHelp) }
            if !store.hasRecovery {
                Button(.siloSyncSaveKit, systemImage: "doc.badge.plus", action: showKit)
            }
            removal
        }
        .formStyle(.grouped)
        .disabled(store.busy)
        .navigationTitle(.siloSyncPasskeys)
        .syncPasskeyPINPrompt(approvalPIN)
        .task(id: entry.id) { nickname = entry.name }
        .onChange(of: phase) { _, phase in
            if phase == .background { running?.cancel(); review = nil }
        }
    }

    private var removal: some View {
        let scope = store.vault.flatMap(SyncBackupReview.init)
        let allowed = scope?.canRemove(entry) == true && store.vault?.pendingRecovery == nil
        return Section {
            Button(.siloSyncRemovePasskey, role: .destructive) { review = scope }
                .disabled(!allowed)
                .confirmationDialog(Text(verbatim: entry.name), isPresented: Binding(
                    get: { review != nil }, set: { if !$0 { review = nil } }
                ), titleVisibility: .visible, presenting: review) { snapshot in
                    Button(.siloSyncRemovePasskey, role: .destructive) { remove(snapshot) }
                    Button(.commonCancel, role: .cancel) {}
                } message: { snapshot in
                    Text(removalMessage(snapshot))
                }
        } footer: {
            if !allowed { Text(.siloSyncPasskeySafety) }
        }
    }

    private func removalMessage(_ snapshot: SyncBackupReview) -> String {
        var survivors = snapshot.keys.filter { $0.id != entry.id && $0.verified }.map(\.name)
        if snapshot.kitID != nil { survivors.append(AppLanguage.string(.siloSyncRecoveryKit)) }
        return [AppLanguage.string(.siloSyncPasskeyRemoveWarning, locale: locale),
                AppLanguage.string(.siloSyncPasskeySurvivors, locale: locale),
                survivors.formatted(.list(type: .and).locale(locale))].joined(separator: "\n")
    }

    private func verify(securityKey: Bool) {
        issue = nil
        running = Task {
            await store.run {
                do {
                    try await approvalPIN.perform {
                        try await store.verifyPasskey(entry, securityKey: securityKey)
                    }
                } catch is CancellationError { return }
                catch SyncFailure.changed { issue = .siloSyncReviewAgain }
                catch SyncFailure.rateLimited(let date) { issue = SyncSettings.error(.rateLimited(until: date)) }
                catch { issue = .siloSyncPasskeyCheckFailed }
            }
        }
    }

    private func remove(_ snapshot: SyncBackupReview) {
        issue = nil
        running = Task {
            await store.run {
                do {
                    try await approvalPIN.perform {
                        try await store.removePasskey(entry, review: snapshot, locale: locale)
                    }
                    removed()
                } catch is CancellationError { return }
                catch SyncFailure.changed { issue = .siloSyncReviewAgain }
                catch SyncFailure.rateLimited(let date) { issue = SyncSettings.error(.rateLimited(until: date)) }
                catch SyncFailure.profilePINRequired { issue = .siloSyncRequestPIN }
                catch { issue = .siloSyncPasskeyRemovalFailed }
            }
        }
    }
}
#endif
