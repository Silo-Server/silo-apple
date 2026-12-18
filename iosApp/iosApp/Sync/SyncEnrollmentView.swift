#if !os(tvOS)
import SwiftUI

struct SyncEnrollmentView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(AppRouter.self) private var router: AppRouter?
    @State private var coordinator: SyncEnrollmentCoordinator
    @State private var unlocked = false
    @State private var authenticated = false
    @State private var pins = [String: String]()
    private struct Conflict {
        let row: SyncEnrollmentAccountRow
        let review: SyncReplacement.Review
        let pin: String
    }
    @State private var conflict: Conflict?
    @State private var selecting = false
    @State private var showingPrivacy = false
    @State private var running: Task<Void, Never>?
    @State private var reviewPresenterID = UUID()
    @State private var promptHeight: CGFloat = 420
    @AppStorage(SyncLaunchOffer.offered) private var launchOffered = false
    @AppStorage(SyncFirstWatch.offered) private var legacyOffered = false
    private let onRequestRenewal: ((SyncEnrollmentResume) -> Void)?
    private let onComplete: (() -> Void)?
    private var store: SyncStore { coordinator.store }

    init(entry: SyncEnrollmentCoordinator.Entry, store: SyncStore? = nil,
         base: String = SyncServices.selected.store,
         onRequestRenewal: ((SyncEnrollmentResume) -> Void)? = nil, onComplete: (() -> Void)? = nil) {
        _coordinator = State(initialValue: SyncEnrollmentCoordinator(entry: entry, store: store ?? .shared, base: base))
        self.onRequestRenewal = onRequestRenewal
        self.onComplete = onComplete
    }

    init(coordinator: SyncEnrollmentCoordinator,
         onRequestRenewal: ((SyncEnrollmentResume) -> Void)? = nil, onComplete: (() -> Void)? = nil) {
        _coordinator = State(initialValue: coordinator)
        // An in-place Add has already completed device authentication.
        // Returning from a child sheet must not undo a subsequent lock.
        _unlocked = State(initialValue: coordinator.step == .resolving)
        self.onRequestRenewal = onRequestRenewal
        self.onComplete = onComplete
    }

    var body: some View {
        Group {
            if coordinator.step == .backup {
                NavigationStack {
                    Form {
                        if unlocked {
                            backupIssues
                            SyncBackupView(
                                store: store,
                                addPasskey: coordinator.addPasskey,
                                hasUnresolvedIssues: coordinator.hasUnresolvedIssues
                            ) { complete() }
                        } else {
                            Button(.siloSyncUnlock) { reauthenticate() }
                        }
                    }
                    .formStyle(.grouped)
                    .syncBackupDestinations(store: store)
                    .navigationTitle(.siloSyncTitle)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                }
                #if os(iOS)
                .presentationDetents([.large])
                #else
                .frame(width: 510, height: 580)
                #endif
            } else if coordinator.step == .enrolling {
                // Give progress a new scroll position. The picker may be
                // scrolled to the bottom when the person taps Turn On.
                prompt(SyncEnrollmentProgress(coordinator: coordinator).padding(.top, 8))
                    .environment(\.colorScheme, .dark)
                    #if os(iOS)
                    .presentationDragIndicator(.hidden)
                    .presentationBackground { SyncEnrollmentProgress.backdrop }
                    #else
                    .background { SyncEnrollmentProgress.backdrop }
                    #endif
            } else {
                prompt(content)
            }
        }
        .privacySensitive()
        .syncAccountReview(store: store, unlocked: unlocked, presenterID: reviewPresenterID)
        .interactiveDismissDisabled(store.busy || coordinator.enabledHere)
        .task { await prepare() }
        .task(id: coordinator.step) {
            if coordinator.step == .completed {
                do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
                complete()
            }
        }
        .onChange(of: coordinator.step) { _, step in
            if coordinator.enabledHere || step == .completed {
                launchOffered = true
                legacyOffered = true
            }
            if step == .dismissed { dismiss() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background {
                if coordinator.enabledHere {
                    // Retain the sheet after activation so the Security step is
                    // never skipped, but clear secrets and require re-unlock.
                    clear()
                    store.recoveryCode = nil
                    coordinator.recoverFromInterruption()
                } else {
                    clear()
                    dismiss()
                }
            }
        }
        .onDisappear {
            if phase == .active && coordinator.step == .choosing {
                launchOffered = true
                legacyOffered = true
            }
            clear()
        }
        .sheet(isPresented: $showingPrivacy) {
            NavigationStack {
                Form { SyncPrivacySection(store: store) }
                    .formStyle(.grouped)
                    .navigationTitle(.siloSyncManagePrivacy)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(.commonDone) { showingPrivacy = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(width: 480, height: 480)
            #endif
        }
        .confirmationDialog(.siloSyncReplacePersonKeyTitle, isPresented: Binding(
            get: { conflict != nil }, set: { if !$0 { conflict = nil } }
        ), titleVisibility: .visible, presenting: conflict) { shown in
            Button(.siloSyncReplacePersonKeyTitle, role: .destructive) {
                retry(shown.row, replacing: shown.review, approvedPIN: shown.pin)
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { shown in
            Text(verbatim: SyncAccount.label(username: shown.row.username, server: shown.row.serverName))
            Text(.siloSyncReplacePersonKeyPrompt)
        }
        .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
            Button(.commonDone) { store.failure = nil }
        } message: { Text(SyncSettings.error(store.failure)) }
    }

    private func prompt(_ page: some View) -> some View {
        page
            .padding(24)
            #if os(iOS)
            .frame(idealWidth: 440, maxWidth: 480)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { promptHeight = $0 }
            .syncScrollIfNeeded()
            .presentationSizing(.fitted)
            .presentationDetents(coordinator.step == .enrolling ? [.height(promptHeight)] : [.height(promptHeight), .large])
            #else
            .syncScrollIfNeeded()
            .frame(width: 470)
            .frame(minHeight: 250, idealHeight: 470, maxHeight: 650)
            #endif
    }

    private var content: some View {
        VStack(spacing: 18) {
            switch coordinator.step {
            case .preparing:
                header(multiple: !store.enabled)
                if store.busy {
                    ProgressView()
                } else if store.failure == nil {
                    Button {
                        running = Task { await prepare() }
                    } label: {
                        Text(.siloSyncUnlock)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                }
                if store.failure != nil {
                    Button(.commonDone) { coordinator.dismiss() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    cancel
                }
            case .choosing:
                if let plan = coordinator.plan { picker(plan) }
            case .resolving:
                if coordinator.enabledHere && !unlocked {
                    header(multiple: !store.enabled)
                    Button {
                        reauthenticate()
                    } label: {
                        Text(.siloSyncUnlock)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                } else {
                    resolutions
                }
            case .completed:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(.siloSyncAddedLogin).font(.headline)
            case .enrolling, .backup, .dismissed: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(store.busy && coordinator.step != .preparing)
    }

    @ViewBuilder private var backupIssues: some View {
        let rows = coordinator.trackedRows.filter { coordinator.memberships[$0.id] != .enrolled }
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: SyncAccount.label(username: row.username, server: row.serverName))
                        Group {
                            if let issue = coordinator.memberships[row.id]?.issue {
                                Text(issue.label)
                            } else if coordinator.memberships[row.id] == .addressOnly {
                                Text(.siloSyncManageAddressSignIn)
                            } else if coordinator.memberships[row.id] == .publishing {
                                Text(.siloSyncPendingChanges)
                            } else {
                                Text(.siloSyncRestoreLater)
                            }
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func header(multiple: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath.icloud.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(multiple ? LocalizedStringResource.siloSyncSetupTitle : .siloSyncAddLoginQuestion)
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if multiple {
                Text(.siloSyncSetupBenefit).font(.subheadline).foregroundStyle(.secondary)
            } else {
                Text(.siloSyncAddLoginDetail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private func picker(_ plan: SyncEnrollmentPlan) -> some View {
        let multiple = coordinator.entry == .existingAccounts &&
            (plan.rows.count > 1 || plan.rows.contains { $0.eligible && !$0.isSelected })
        if selecting || (coordinator.entry == .existingAccounts && store.vault?.previousLogins != nil) {
            Text(.siloSyncSetupReview).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(.siloSyncSetupSeparateProfiles).font(.subheadline).foregroundStyle(.secondary)
        } else {
            header(multiple: !store.enabled)
        }

        if !store.enabled {
            ForEach(store.verifiedAccounts) { account in
                Label { Text(verbatim: account.displayLabel) } icon: { Image(systemName: "checkmark.circle.fill") }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if multiple {
            HStack {
                LabeledContent { Text(verbatim: LocaleFormat.integer(plan.selected.count, locale: locale)) }
                    label: { Text(.siloSyncSetupIncluded) }
                if !selecting {
                    Button(.siloSyncChangeSelection) { selecting = true }
                }
            }
        }
        ForEach(plan.groups) { group in
            let visible = group.rows.filter { selecting || ($0.isSelected && $0.eligible) || !multiple }
            if !visible.isEmpty {
                serverGroup(group, rows: visible)
            }
        }
        if selecting {
            Button(.commonDone) { selecting = false }
                .siloPrimaryButton()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!coordinator.canSubmit)
            if !coordinator.canSubmit { cancel }
        } else {
            if !store.enabled {
                Label(.siloSyncSetupPrivacy, systemImage: "lock.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                perform { await coordinator.enroll() }
            } label: {
                Text(store.enabled ? LocalizedStringResource.siloSyncAddLoginAction : .siloSyncTurnOnSync)
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .siloPrimaryButton()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .disabled(!coordinator.canSubmit)
            cancel
            if !store.enabled {
                Button(.siloSyncManagePrivacy) { showingPrivacy = true }
                    .font(.footnote)
            }
        }
    }

    private func serverGroup(_ group: SyncEnrollmentServerGroup, rows: [SyncEnrollmentAccountRow]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            let eligible = rows.filter(\.eligible)
            if selecting && eligible.count > 1 {
                Toggle(isOn: Binding(get: { eligible.allSatisfy(\.isSelected) }, set: { included in
                    for row in eligible { coordinator.select(row.id, included: included) }
                })) { Text(verbatim: group.displayName).font(.headline) }
            } else {
                Text(verbatim: group.displayName).font(.headline)
            }
            if let host = group.host { Text(verbatim: host).font(.caption).foregroundStyle(.secondary) }
            ForEach(rows) { row in
                let duplicate = group.rows.contains { $0.id != row.id && $0.username == row.username }
                if selecting && row.eligible {
                    Toggle(isOn: Binding(get: { row.isSelected }, set: { coordinator.select(row.id, included: $0) })) {
                        account(row, disambiguate: duplicate)
                    }
                } else {
                    HStack(spacing: 10) {
                        account(row, disambiguate: duplicate)
                        Spacer(minLength: 8)
                        if !row.eligible { statusBadge(for: row.status) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
    }

    private var cancel: some View {
        Button(.siloSyncSetupLater, role: .cancel) {
            if coordinator.step == .choosing {
                launchOffered = true
                legacyOffered = true
            }
            coordinator.dismiss()
        }
        .keyboardShortcut(.cancelAction)
    }

    @ViewBuilder private func statusBadge(for status: SyncAccountMembershipStatus) -> some View {
        switch status {
        case .synced, .addressOnly:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .needsSignIn, .needsAttention, .publishing:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        case .paired:
            Image(systemName: "person.2")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        case .notSynced:
            EmptyView()
        }
    }

    private func account(_ row: SyncEnrollmentAccountRow, disambiguate: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !row.username.isEmpty { Text(verbatim: row.username).font(.body.weight(.medium)) }
            if disambiguate, let id = row.selection.user {
                Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
            }
            if !row.eligible {
                switch row.status {
                case .paired: Text(.siloSyncMatchShared)
                case .needsSignIn: Text(.accountSignInAgain)
                case .synced: Text(.siloSyncAccounts)
                case .addressOnly: Text(.siloSyncAddressSaved)
                case .publishing: pendingStatus
                default: Text(.siloSyncAttention)
                }
            }
        }
        .opacity(row.eligible ? 1 : 0.65)
    }

    @ViewBuilder private var resolutions: some View {
        Text(.siloSyncAttention)
            .font(.title2.bold())
        if let failure = coordinator.activationFailure {
            Text(SyncSettings.error(failure)).foregroundStyle(.secondary)
            if let deadline = coordinator.activationRetryDate {
                TimelineView(.explicit([Date.now, deadline].sorted())) { context in
                    Button(.commonRetry) { perform { await coordinator.retryActivation() } }
                        .disabled(context.date < deadline)
                }
            } else {
                Button(.commonRetry) { perform { await coordinator.retryActivation() } }
            }
        }
        ForEach(coordinator.trackedRows) { row in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: row.username).font(.headline)
                Text(verbatim: row.serverName).foregroundStyle(.secondary)
                resolution(row)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
        #if DEBUG
        if let code = store.activationDiagnostic {
            Text(verbatim: code)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        #endif
        Button {
            pins.removeAll()
            coordinator.finishResolution()
        } label: {
            Text(coordinator.enabledHere ? LocalizedStringResource.setupContinue : .commonDone)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .siloPrimaryButton()
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
    }

    @ViewBuilder private func resolution(_ row: SyncEnrollmentAccountRow) -> some View {
        switch coordinator.memberships[row.id] {
        case .requiresPIN: pinField(row)
        case .requiresRenewal:
            Button(.accountSignInAgain) {
                guard let request = coordinator.resume(for: row) else { return }
                dismiss()
                if let onRequestRenewal { onRequestRenewal(request) }
                else { router?.beginSyncRenewal(request) }
            }
            .disabled(onRequestRenewal == nil && router?.canOpenSyncAccount != true)
        case .keyConflict(let replacement):
            Button(.siloSyncReplacePersonKeyTitle, role: .destructive) {
                conflict = Conflict(row: row, review: replacement, pin: pins.removeValue(forKey: row.id) ?? "")
            }
        case .enrolled:
            if store.enabled && coordinator.activationFailure == nil {
                Label(.siloSyncRestoreReady, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                pendingStatus
            }
        case .addressOnly:
            Text(.siloSyncAddressSaved)
            Text(.siloSyncManageAddressSignIn).font(.subheadline).foregroundStyle(.secondary)
        case .publishing: pendingStatus
        case .awaitingApproval:
            Text(.siloSyncRestoreApproval)
            Text(.siloSyncRestoreApprovalHelp).font(.subheadline).foregroundStyle(.secondary)
        case .denied: Text(.siloSyncAccessDeclined)
        case .changed: Text(.siloSyncIdentityError)
        case .unavailable:
            Text(SyncSettings.error(coordinator.membershipFailures[row.id] ?? .unavailable))
            Button(.commonRetry) { retry(row) }
        default: Text(.siloSyncRestoreLater)
        }
    }

    @ViewBuilder private var pendingStatus: some View {
        if case .rateLimited = coordinator.activationFailure {
            Label(.requestsShortPending, systemImage: "clock").foregroundStyle(.secondary)
        } else {
            Text(.siloSyncPendingChanges)
        }
    }

    @ViewBuilder private func pinField(_ row: SyncEnrollmentAccountRow) -> some View {
        Text(.siloSyncNeedsPIN)
        SecureField(AppLanguage.string(.siloSyncProfileMainPIN, locale: locale), text: Binding(
            get: { pins[row.id] ?? "" }, set: { pins[row.id] = $0 }
        ))
        #if os(iOS)
        .keyboardType(.numberPad)
        #endif
        Button(.commonRetry) { retry(row) }.disabled(!SyncProfiles.validPIN(pins[row.id] ?? ""))
        Text(.pinForgot).font(.footnote).foregroundStyle(.secondary)
    }

    private func retry(_ row: SyncEnrollmentAccountRow, replacing replacement: SyncReplacement.Review? = nil,
                       approvedPIN: String? = nil) {
        perform {
            let pin = approvedPIN ?? pins.removeValue(forKey: row.id) ?? ""
            await coordinator.retry(row, pin: pin, replacement: replacement)
            if case .keyConflict = coordinator.memberships[row.id], phase != .background, !Task.isCancelled { pins[row.id] = pin }
        }
    }

    private func prepare() async {
        guard coordinator.step == .preparing else { return }
        await store.runWhenIdle {
            let deferUnlock: Bool = switch coordinator.entry {
            case .firstLogin: store.enabled || SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store)
            case .addAccount: false
            case .existingAccounts: SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store)
            case .resume: SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store)
            }
            if !deferUnlock {
                try await SyncAuthPolicy.unlock(locale: locale)
                authenticated = true
            }
            guard phase != .background, !Task.isCancelled else { throw CancellationError() }
            if case .addAccount = coordinator.entry, !store.enabled { throw SyncFailure.changed }
            try coordinator.prepare(accounts: AccountStore.shared.accounts(), servers: ServerRegistry.shared.entries,
                                    activeID: AccountScope.current?.localAccountId)
            if let plan = coordinator.plan, plan.eligibleCount > 0, !coordinator.canSubmit {
                selecting = true
            }
            unlocked = true
            if coordinator.entry.startsImmediately {
                store.setAccountReviewPresenter(reviewPresenterID, active: true)
                await coordinator.enroll()
            }
        }
    }

    private func reauthenticate() {
        running = Task {
            await store.runWhenIdle {
                try await SyncAuthPolicy.unlock(locale: locale)
                guard phase != .background, !Task.isCancelled else { throw CancellationError() }
                unlocked = true
                authenticated = true
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        running = Task {
            await store.run {
                guard unlocked, phase != .background else { throw CancellationError() }
                if coordinator.step == .choosing && !authenticated &&
                    !SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store) {
                    try await SyncAuthPolicy.unlock(locale: locale)
                    guard unlocked, phase != .background else { throw CancellationError() }
                    authenticated = true
                }
                await action()
            }
        }
    }

    private func complete() {
        onComplete?()
        coordinator.dismiss()
    }

    private func clear() {
        running?.cancel()
        store.setAccountReviewPresenter(reviewPresenterID, active: false)
        pins.removeAll()
        conflict = nil
        showingPrivacy = false
        unlocked = false
        authenticated = false
    }
}

#endif
