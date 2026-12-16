#if !os(tvOS)
import SwiftUI

/// Used inside a Form. Supplying onDone adds the onboarding exit and its
/// confirmation. Settings can keep managing both ways to open the list.
struct SyncBackupView: View {
    let store: SyncStore
    var addPasskey: (@MainActor () async throws -> Void)? = nil
    var hasUnresolvedIssues = false
    var onDone: (() -> Void)? = nil

    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var alternative = false
    @State private var confirmSkip = false
    @State private var hasRecoveryDraft = false
    @State private var saving: Task<Void, Never>?

    var body: some View {
        if onDone != nil {
            Section {
                if hasUnresolvedIssues {
                    Label {
                        Text(.siloSyncAttention).font(.headline)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } else {
                    Label {
                        Text(.siloSyncReady).font(.headline)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
            }
        }
        Section {
            if store.hasPasskey && onDone != nil {
                Label {
                    Text(.siloSyncAddPasskey).font(.headline)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else if store.hasPasskey {
                Button {
                    savePasskey()
                } label: {
                    Label {
                        Text(.siloSyncAddPasskey)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                .disabled(store.busy)
            } else {
                Button {
                    savePasskey()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "person.badge.key")
                        Text(.siloSyncAddPasskey).font(.headline)
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
                .siloPrimaryButton()
                .controlSize(.large)
                .disabled(store.busy)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }
        } footer: {
            if alternative { Text(.siloSyncPasskeyAlternative) }
        }
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                SyncRecoverySection(
                    store: store,
                    offered: .constant(false),
                    requestSkip: {},
                    embedded: true,
                    hasDraft: $hasRecoveryDraft
                )
            } label: {
                Label {
                    Text(.siloSyncRecoveryKit)
                } icon: {
                    Image(systemName: store.hasRecovery ? "checkmark.circle.fill" : "key")
                        .foregroundStyle(store.hasRecovery ? .green : .secondary)
                }
            }
        } footer: {
            if onDone != nil && !store.hasRecovery {
                Text(.siloSyncSavingLater)
            }
        }
        .disabled(store.busy)
        .onChange(of: store.vault?.pendingRecovery != nil, initial: true) { _, pending in
            if pending { expanded = true }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                saving?.cancel()
                confirmSkip = false
                expanded = false
                hasRecoveryDraft = false
                store.recoveryCode = nil
            }
        }
        if let onDone {
            let readyToFinish = (store.hasPasskey || store.hasRecovery) && !hasRecoveryDraft
            Section {
                if store.busy { ProgressView() }
                if readyToFinish {
                    Button {
                        onDone()
                    } label: {
                        Text(.commonDone)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.busy)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                } else {
                    Button(.commonDone) {
                        if store.hasPasskey || store.hasRecovery { onDone() }
                        else { confirmSkip = true }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.busy || hasRecoveryDraft)
                    .confirmationDialog(.siloSyncSkipKit, isPresented: $confirmSkip, titleVisibility: .visible) {
                        Button(.siloSyncSetupLater, action: onDone)
                        Button(.commonCancel, role: .cancel) {}
                    } message: { Text(.siloSyncSkipWarning) }
                }
            }
        }
    }

    private func savePasskey() {
        saving = Task {
            await store.run {
                do {
                    if let addPasskey { try await addPasskey() }
                    else { try await store.addPasskey() }
                    alternative = false
                } catch is CancellationError { return }
                catch SyncFailure.unsupported {
                    alternative = true
                    expanded = true
                }
            }
        }
    }
}
#endif
