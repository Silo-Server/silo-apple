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
    }
    @State private var conflict: Conflict?
    @State private var review: SyncEnrollmentAccountRow?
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
        self.onRequestRenewal = onRequestRenewal
        self.onComplete = onComplete
    }

    var body: some View {
        Group {
            if coordinator.step == .backup {
                NavigationStack {
                    Form {
                        if unlocked {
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
                    .navigationTitle(.siloSyncSecurity)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                }
                #if os(iOS)
                .presentationDetents([.large])
                #else
                .frame(width: 510, height: 580)
                #endif
            } else {
                content
                    .padding(24)
                    #if os(iOS)
                    .frame(idealWidth: 440, maxWidth: 480)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { promptHeight = $0 }
                    .syncScrollIfNeeded()
                    .presentationSizing(.fitted)
                    .presentationDetents([.height(promptHeight), .large])
                    #else
                    .syncScrollIfNeeded()
                    .frame(width: 470)
                    .frame(minHeight: 250, idealHeight: 470, maxHeight: 650)
                    #endif
            }
        }
        .privacySensitive()
        .syncAccountReview(store: store, unlocked: unlocked, presenterID: reviewPresenterID)
        .interactiveDismissDisabled(store.busy || coordinator.enabledHere)
        .task { await prepare() }
        .task(id: coordinator.step) {
            if coordinator.step == .completed && tvInviteTargets.isEmpty {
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
        .sheet(item: $review) { row in
            if let target = coordinator.member(for: row) {
                SyncEnrollmentProfileReview(store: store, target: target, login: row.selection) { outcome in
                    coordinator.reviewed(row, outcome: outcome)
                }
            }
        }
        .confirmationDialog(.siloSyncReplacePersonKeyTitle, isPresented: Binding(
            get: { conflict != nil }, set: { if !$0 { conflict = nil } }
        ), titleVisibility: .visible, presenting: conflict) { shown in
            Button(.siloSyncReplacePersonKeyTitle, role: .destructive) { retry(shown.row, replacing: shown.review) }
            Button(.commonCancel, role: .cancel) { pins[shown.row.id] = nil }
        } message: { shown in
            Text(verbatim: SyncAccount.label(username: shown.row.username, server: shown.row.serverName))
            Text(.siloSyncReplacePersonKeyPrompt)
        }
        .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
            Button(.commonDone) { store.failure = nil }
        } message: { Text(SyncSettings.error(store.failure)) }
    }

    private var content: some View {
        VStack(spacing: 18) {
            switch coordinator.step {
            case .preparing:
                header(multiple: coordinator.entry == .existingAccounts)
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
            case .enrolling:
                ProgressView()
                Text(.siloSyncTitle).font(.headline)
                if let active = coordinator.currentRow {
                    Text(verbatim: SyncAccount.label(username: active.username, server: active.serverName))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if coordinator.totalRows > 1 {
                    Text(verbatim: "\(min(coordinator.completedRows + 1, coordinator.totalRows)) / \(coordinator.totalRows)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .resolving:
                if coordinator.enabledHere && !unlocked {
                    header(multiple: coordinator.entry == .existingAccounts && (coordinator.plan?.rows.count ?? 0) > 1)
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
                Text(.siloSyncAccountAdded).font(.headline)
                #if os(iOS)
                if !tvInviteTargets.isEmpty {
                    Text(.siloSyncAlsoInvite)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    ForEach(tvInviteTargets) { member in
                        HStack {
                            if tvInviteTargets.count > 1 {
                                Text(verbatim: member.displayLabel)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            SyncTVInviteMenu(store: store, account: member)
                                .buttonStyle(.bordered)
                        }
                    }
                    Button {
                        complete()
                    } label: {
                        Text(.commonDone)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                }
                #endif
            case .backup, .dismissed: EmptyView()
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(store.busy && coordinator.step != .preparing)
    }

    private func header(multiple: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.triangle.2.circlepath.icloud.fill")
                .font(.system(size: 44))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(multiple ? LocalizedStringResource.siloSyncSetupOffer : .siloSyncAddLoginQuestion)
                .font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(.siloSyncIntro).font(.subheadline).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder private func picker(_ plan: SyncEnrollmentPlan) -> some View {
        @Bindable var model = coordinator
        let multiple = coordinator.entry == .existingAccounts && plan.rows.count > 1
        header(multiple: multiple)
        ForEach(plan.groups) { group in
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: group.displayName).font(.headline)
                if let host = group.host { Text(verbatim: host).font(.caption).foregroundStyle(.secondary) }
                ForEach(group.rows) { row in
                    if multiple && row.eligible {
                        Toggle(isOn: Binding(get: { row.isSelected }, set: { coordinator.select(row.id, included: $0) })) {
                            account(row)
                        }
                    } else {
                        HStack(spacing: 10) {
                            account(row)
                            Spacer(minLength: 8)
                            if !row.eligible {
                                statusBadge(for: row.status)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16))
        }
        if multiple {
            LabeledContent { Text(verbatim: LocaleFormat.integer(plan.selected.count, locale: locale)) }
                label: { Text(.siloSyncSetupIncluded) }
        }
        Toggle(.siloSyncProfileUse, isOn: $model.syncProfiles)
        Text(multiple ? LocalizedStringResource.siloSyncSetupDetails : .siloSyncAddLoginDetail)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        Button {
            perform { await coordinator.enroll() }
        } label: {
            Text(store.enabled ? LocalizedStringResource.siloSyncAddLoginAction : .siloSyncEnable)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .siloPrimaryButton()
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(plan.selected.isEmpty && (store.enabled || store.accounts.isEmpty))
        cancel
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
        case .synced:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .needsSignIn, .needsAttention:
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

    private func account(_ row: SyncEnrollmentAccountRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !row.username.isEmpty { Text(verbatim: row.username).font(.body.weight(.medium)) }
            if !row.eligible {
                switch row.status {
                case .paired: Text(.siloSyncMatchShared)
                case .needsSignIn: Text(.accountSignInAgain)
                case .synced: Text(.siloSyncAccounts)
                default: Text(.siloSyncAttention)
                }
            }
        }
        .opacity(row.eligible ? 1 : 0.65)
    }

    @ViewBuilder private var resolutions: some View {
        Text(coordinator.allMembershipsEnrolled && coordinator.enabledHere
             ? LocalizedStringResource.siloSyncProfileReview : .siloSyncAttention)
            .font(.title2.bold())
        if let failure = coordinator.activationFailure {
            Text(SyncSettings.error(failure)).foregroundStyle(.secondary)
            Button(.commonRetry) { perform { await coordinator.retryActivation() } }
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
            Button(.siloSyncReplacePersonKeyTitle, role: .destructive) { conflict = Conflict(row: row, review: replacement) }
        case .enrolled:
            Label(.siloSyncAccountAdded, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            switch coordinator.profiles[row.id] {
            case .requiresPIN: pinField(row)
            case .reviewRequired: Button(.siloSyncProfileReview) { review = row }
            case .awaitingLibraries: Text(.siloSyncProfileWaitingLibraries)
            case .unsupported: Text(.siloSyncUnsupported)
            case .unavailable:
                Text(.siloSyncProfilePending)
                Button(.commonRetry) { retry(row) }
            default: EmptyView()
            }
        case .denied: Text(.errorPermissionDenied)
        case .changed: Text(.siloSyncIdentityError)
        case .unavailable:
            Text(SyncSettings.error(coordinator.membershipFailures[row.id] ?? .unavailable))
            Button(.commonRetry) { retry(row) }
        default: Text(.siloSyncRestoreLater)
        }
    }

    @ViewBuilder private func pinField(_ row: SyncEnrollmentAccountRow) -> some View {
        SecureField(AppLanguage.string(.siloSyncProfileMainPIN, locale: locale), text: Binding(
            get: { pins[row.id] ?? "" }, set: { pins[row.id] = $0 }
        ))
        #if os(iOS)
        .keyboardType(.numberPad)
        #endif
        Button(.commonRetry) { retry(row) }.disabled(!SyncProfiles.validPIN(pins[row.id] ?? ""))
    }

    private func retry(_ row: SyncEnrollmentAccountRow, replacing replacement: SyncReplacement.Review? = nil) {
        perform {
            let pin = pins.removeValue(forKey: row.id) ?? ""
            await coordinator.retry(row, pin: pin, replacement: replacement)
            if case .keyConflict = coordinator.memberships[row.id], phase != .background, !Task.isCancelled { pins[row.id] = pin }
        }
    }

    private func prepare() async {
        guard coordinator.step == .preparing else { unlocked = true; return }
        await store.runWhenIdle {
            let deferUnlock: Bool = switch coordinator.entry {
            case .firstLogin, .addAccount: true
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
            unlocked = true
            if case .resume = coordinator.entry {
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

    private var tvInviteTargets: [SyncAccount] {
        #if os(iOS)
        guard !store.pairedTVs.isEmpty else { return [] }
        return coordinator.trackedRows.compactMap { row in
            guard coordinator.memberships[row.id] == .enrolled else { return nil }
            return coordinator.member(for: row)
        }
        #else
        return []
        #endif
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
        review = nil
        unlocked = false
        authenticated = false
    }
}

/// The ordinary Settings form can select any current account session. Here the
/// selection and epoch from enrollment must survive through the final write.
private struct SyncEnrollmentProfileReview: View {
    let store: SyncStore
    let target: SyncAccount
    let login: SyncLoginSelection
    let completed: (SyncEnrollmentProfileOutcome) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @State private var draft: SyncProfiles?
    @State private var pin = ""

    var body: some View {
        NavigationStack {
            Form {
                Text(verbatim: target.displayLabel)
                if let choice = Binding($draft) {
                    SyncProfilesForm(draft: choice) { _ in store.failure = .changed }
                    SecureField(AppLanguage.string(.siloSyncProfileMainPIN, locale: locale), text: $pin)
                    if choice.wrappedValue.sensitive {
                        if choice.wrappedValue.deleted.isEmpty {
                            Button(.siloSyncProfileApply) { save(choice.wrappedValue, accept: true) }
                        }
                        Button(.siloSyncProfileRestore) { save(choice.wrappedValue, accept: false) }
                    } else { Button(.siloSyncProfileUse) { save(choice.wrappedValue, accept: false) } }
                    Button(.siloSyncProfileSeparate) {
                        Task { await store.run {
                            try await store.chooseSeparate(target, pin: "", expectedLogin: login)
                            completed(.separate)
                            dismiss()
                        } }
                    }
                }
                if let error = store.failure { Text(SyncSettings.error(error)).foregroundStyle(.red) }
                if store.busy { ProgressView() }
            }
            .formStyle(.grouped)
            .disabled(store.busy)
            .navigationTitle(.siloSyncProfileReview)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) { dismiss() }.disabled(store.busy)
                }
            }
        }
        .interactiveDismissDisabled(store.busy)
        .privacySensitive()
        .task {
            await store.runWhenIdle {
                let current = try await store.profileReview(target, expectedLogin: login)
                guard current.account.consent == nil else { throw SyncFailure.changed }
                switch SyncEnrollmentProfiles.prepareDefault(from: current) {
                case .review(let proposed, _), .ready(let proposed): draft = proposed
                case .unsupported: draft = current
                }
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { draft = nil; pin = ""; dismiss() }
        }
        #if os(macOS)
        .frame(width: 480, height: 560)
        #endif
    }

    private func save(_ choice: SyncProfiles, accept: Bool) {
        Task { await store.run {
            do {
                let result = try await store.applyEnrollmentProfiles(choice, pin: pin, expectedLogin: login, accept: accept)
                completed(result)
                dismiss()
            } catch {
                // Once consent is committed, reopening review would fail with `.changed`.
                // Surface the delivery failure on the coordinator row so Retry stays available.
                if store.verifiedAccounts.contains(where: {
                    $0.id == target.id && $0.join == target.join && $0.consent == true
                }) {
                    #if DEBUG
                    store.recordActivationDiagnostic(error)
                    #endif
                    completed(error as? SyncFailure == .profilePINRequired ? .requiresPIN : .unavailable)
                    dismiss()
                    return
                }
                throw error
            }
        } }
    }
}
#endif
