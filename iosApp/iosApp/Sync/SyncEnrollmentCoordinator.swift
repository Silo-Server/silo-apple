#if !os(tvOS)
import Foundation
import Observation

@MainActor @Observable
final class SyncEnrollmentCoordinator: Identifiable {
    enum Entry: Equatable {
        case firstLogin(SyncLoginSelection), existingAccounts, addAccount(SyncLoginSelection), resume(SyncEnrollmentResume)

        /// The Accounts action and an explicit sign-in retry already identify
        /// the chosen login. A new-login offer still needs the person's tap.
        var startsImmediately: Bool {
            switch self {
            case .addAccount, .resume: true
            case .firstLogin, .existingAccounts: false
            }
        }
    }

    enum Step { case preparing, choosing, enrolling, resolving, backup, completed, dismissed }

    enum MembershipOutcome: Equatable {
        case enrolled, addressOnly, publishing, requiresPIN, requiresRenewal, keyConflict(SyncReplacement.Review)
        case unavailable, awaitingApproval, denied, changed, skipped

        var issue: SyncEnrollmentIssue.Reason? {
            switch self {
            case .requiresPIN: .pin
            case .requiresRenewal: .renewal
            case .keyConflict: .conflict
            case .unavailable: .offline
            case .awaitingApproval: .approval
            case .denied: .denied
            case .changed: .changed
            case .publishing, .enrolled, .addressOnly, .skipped: nil
            }
        }
    }

    typealias Enroll = @MainActor (SyncEnrollmentAccountRow, String, SyncReplacement.Review?) async throws -> String?
    let entry: Entry
    let store: SyncStore
    let base: String
    private let enrollAccount: Enroll
    private let enableSync: @MainActor (String) async throws -> Void
    let addPasskey: @MainActor () async throws -> Void
    private(set) var plan: SyncEnrollmentPlan?
    private(set) var step: Step = .preparing
    private(set) var memberships = [String: MembershipOutcome]()
    private(set) var membershipFailures = [String: SyncFailure]()
    private(set) var activationFailure: SyncFailure?
    private(set) var enabledHere = false
    private(set) var currentRow: SyncEnrollmentAccountRow?
    private var members = [String: SyncJoinReview]()
    private var pendingOutcomes = [String: MembershipOutcome]()
    private var record: Data?
    private var localMembers = [SyncJoinReview]()

    var trackedRows: [SyncEnrollmentAccountRow] { plan?.selected ?? [] }
    var totalRows: Int { trackedRows.count }
    var canSubmit: Bool { totalRows > 0 || (!store.enabled && !localMembers.isEmpty) }
    var hasUnresolvedIssues: Bool {
        activationFailure != nil || trackedRows.contains {
            memberships[$0.id] != .enrolled && memberships[$0.id] != .addressOnly
        }
    }

    struct Progress {
        let rows: [SyncEnrollmentAccountRow]
        let index: Int?
        let total: Int
        let attention: Int
    }

    func progress(limit: Int) -> Progress {
        let rows = trackedRows
        // A retry can revisit any account. Keep that account in view.
        let index = currentRow.flatMap { active in rows.firstIndex { $0.selection == active.selection } }
        let issues = rows.filter { row in
            guard row.id != currentRow?.id, let result = memberships[row.id] else { return false }
            return result.issue != nil || result == .skipped
        }
        let visible: [SyncEnrollmentAccountRow]
        if let index {
            let start = max(0, min(index - limit / 2, rows.count - limit))
            visible = Array(rows.dropFirst(start).prefix(limit))
        } else if rows.count > limit, !issues.isEmpty {
            // The store write can still be in progress after a partial batch.
            // Show failed accounts first even if they were attempted earlier.
            let ids = Set(issues.map(\.id))
            visible = Array((issues + rows.filter { !ids.contains($0.id) }).prefix(limit))
        } else {
            visible = Array(rows.suffix(limit))
        }
        return Progress(rows: visible, index: index, total: rows.count, attention: issues.count)
    }

    init(entry: Entry, store: SyncStore, base: String = SyncServices.selected.store,
         enrollAccount: Enroll? = nil, enableSync: (@MainActor (String) async throws -> Void)? = nil,
         addPasskey: (@MainActor () async throws -> Void)? = nil) {
        self.entry = entry
        self.store = store
        self.base = base
        self.enrollAccount = enrollAccount ?? { row, pin, replacement in
            let selection = row.selection
            @MainActor func currentLogin() throws -> Account {
                guard let login = try AccountStore.shared.account(row.id, onServer: selection.server),
                      selection.matches(login), login.origin == row.origin,
                      let entry = ServerRegistry.shared.entry(with: selection.server), entry.url == login.origin,
                      let deployment = entry.verifiedServerId, deployment == row.verifiedServer else {
                    throw SyncFailure.changed
                }
                return login
            }
            let login = try currentLogin()
            let checked = SyncEnrollmentPlan(accounts: [login], servers: ServerRegistry.shared.entries,
                                             activeID: row.id, store: store, reviewingLogin: true)
            guard let current = checked.selected.first, current.priorJoin == row.priorJoin, current.status == row.status
            else { throw SyncFailure.changed }
            store.keyReview = replacement
            let scope = try await store.newSession(local: login, pin: pin, replacePersonKey: replacement != nil)
            try store.connected(currentLogin())
            return scope
        }
        self.enableSync = enableSync ?? { try await store.enable(at: $0) }
        self.addPasskey = addPasskey ?? { try await store.addPasskey() }
        if case .resume(let resume) = entry { enabledHere = resume.enabledHere }
    }

    func prepare(accounts: [Account], servers: [ServerEntry], activeID: String?) throws {
        guard step == .preparing, let vault = store.vault, vault.uncertainDelete == nil,
              vault.pendingRecovery == nil else { throw SyncFailure.changed }
        let candidates: [Account]
        switch entry {
        case .existingAccounts: candidates = accounts
        case .firstLogin(let selection), .addAccount(let selection):
            guard let login = accounts.first(where: selection.matches) else { throw SyncFailure.changed }
            if case .addAccount = entry, !store.enabled { throw SyncFailure.changed }
            candidates = [login]
        case .resume(let resume):
            guard let renewed = accounts.first(where: resume.login.matches),
                  resume.record == vault.remote?.record, resume.base == base,
                  servers.contains(where: { $0.id == renewed.serverId && $0.verifiedServerId == resume.deployment })
            else { throw SyncFailure.changed }
            candidates = [renewed]
        }
        var choices = SyncEnrollmentPlan(accounts: candidates, servers: servers, activeID: activeID, store: store,
                                         reviewingLogin: entry.startsImmediately)
        if entry == .existingAccounts, let previous = vault.previousLogins {
            for index in choices.rows.indices {
                let row = choices.rows[index]
                choices.rows[index].isSelected = row.eligible && previous.contains {
                    $0.server == row.verifiedServer && $0.account == row.selection.user
                }
            }
        }
        if entry != .existingAccounts && choices.selected.isEmpty { throw SyncFailure.changed }
        record = vault.remote?.record
        localMembers = store.verifiedAccounts.map(SyncJoinReview.init)
        plan = choices
        step = .choosing
    }

    func select(_ id: String, included: Bool) {
        guard step == .choosing, let i = plan?.rows.firstIndex(where: { $0.id == id && $0.eligible }) else { return }
        plan?.rows[i].isSelected = included
    }

    func enroll() async {
        guard step == .choosing, let plan, canSubmit else { return }
        step = .enrolling
        for row in plan.rows {
            guard !Task.isCancelled else { recoverFromInterruption(); return }
            if row.eligible && row.isSelected {
                currentRow = row
                await attempt(row, pin: "", replacement: nil)
            } else { memberships[row.id] = .skipped }
        }
        currentRow = nil
        await activate()
    }

    func retry(_ row: SyncEnrollmentAccountRow, pin: String = "", replacement: SyncReplacement.Review? = nil) async {
        guard step == .resolving, let current = trackedRows.first(where: { $0.selection == row.selection }) else { return }
        if let replacement {
            guard memberships[row.id] == .keyConflict(replacement), replacement.epoch == row.selection.epoch else { return }
        } else {
            guard memberships[row.id] == .requiresPIN || memberships[row.id] == .unavailable else { return }
        }
        step = .enrolling
        currentRow = current
        await attempt(current, pin: pin, replacement: replacement)
        currentRow = nil
        await activate()
    }

    private func attempt(_ row: SyncEnrollmentAccountRow, pin: String, replacement: SyncReplacement.Review?) async {
        store.keyReview = nil
        let previousOutcome = memberships[row.id]
        let previousFailure = membershipFailures[row.id]
        membershipFailures[row.id] = nil
        defer { store.keyReview = nil }
        do {
            guard let vault = store.vault, vault.remote?.record == record, vault.uncertainDelete == nil,
                  vault.pendingRecovery == nil else { throw SyncFailure.changed }
            try Task.checkCancellation()
            let scope = try await enrollAccount(row, pin, replacement)
            // Password-only servers return no scope. The saved session epoch,
            // address and user must still identify exactly this membership.
            guard store.vault?.remote?.record == record, let target = store.verifiedAccounts.first(where: { member in
                (scope == nil || member.id == scope) && member.account == row.selection.user &&
                    member.contains(row.origin) && row.verifiedServer == member.server &&
                    store.vault?.sessionEpochs?[member.id] == row.selection.epoch
            }) else { throw SyncFailure.changed }
            members[row.id] = SyncJoinReview(target)
            let result: MembershipOutcome = scope == nil ? .addressOnly : .enrolled
            if store.vault?.publication != nil || store.vault?.pending[target.id] != nil {
                pendingOutcomes[row.id] = result
                memberships[row.id] = .publishing
            } else {
                memberships[row.id] = result
            }
        } catch {
            #if DEBUG
            store.recordActivationDiagnostic(error)
            #endif
            if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                memberships[row.id] = previousOutcome ?? .unavailable
                if previousOutcome != nil { membershipFailures[row.id] = previousFailure }
                return
            }
            switch error as? SyncFailure {
            case .profilePINRequired: memberships[row.id] = .requiresPIN
            case .renewSignIn, .sessionCannotManageKeys, .providerRenewal, .server(401):
                memberships[row.id] = .requiresRenewal
            case .personKeyConflict:
                if let review = store.keyReview, review.epoch == row.selection.epoch {
                    memberships[row.id] = .keyConflict(review)
                } else { memberships[row.id] = .changed }
            case .approvalRequired: memberships[row.id] = .awaitingApproval
            case .approvalDenied, .providerDenied, .server(403): memberships[row.id] = .denied
            case .changed, .identity: memberships[row.id] = .changed
            default:
                if error is CancellationError {
                    memberships[row.id] = .skipped
                } else {
                    memberships[row.id] = .unavailable
                    membershipFailures[row.id] = error as? SyncFailure ?? .unavailable
                }
            }
        }
        rememberResult(for: row)
    }

    private func rememberResult(for row: SyncEnrollmentAccountRow) {
        guard var state = store.vault, state.remote?.record == record,
              let deployment = row.verifiedServer, let outcome = memberships[row.id], outcome != .skipped else { return }
        let issue = outcome.issue.map { SyncEnrollmentIssue(login: row.selection, deployment: deployment, reason: $0) }
        guard state.enrollmentIssues?[row.id] != issue else { return }
        if state.enrollmentIssues == nil { state.enrollmentIssues = [:] }
        state.enrollmentIssues?[row.id] = issue
        do { try store.save(state) }
        catch { store.failure = .storage }
    }

    var activationRetryDate: Date? {
        guard case .rateLimited(let date) = activationFailure else { return nil }
        return date
    }

    func retryActivation() async {
        guard step == .resolving, activationFailure != nil else { return }
        step = .enrolling
        await activate()
    }

    private func activate() async {
        if Task.isCancelled { recoverFromInterruption(); return }
        // A retry for another account can reach this path too. Avoid
        // generating a second App Attest key during the same wait.
        if let deadline = activationRetryDate, deadline > .now {
            step = .resolving
            return
        }
        activationFailure = nil
        guard let vault = store.vault, vault.remote?.record == record, vault.uncertainDelete == nil,
              vault.pendingRecovery == nil else { activationFailure = .changed; step = .resolving; return }
        // Enrollment adds logins only. Sharing profiles requires a separate review,
        // and leaving that review unanswered must preserve nil consent.
        let verified = store.verifiedAccounts
        for row in trackedRows {
            guard let review = members[row.id] else { continue }
            if review.current(in: verified) == nil || vault.sessionEpochs?[review.id] != row.selection.epoch {
                memberships[row.id] = .changed
                members[row.id] = nil
                pendingOutcomes[row.id] = nil
            } else if vault.publication == nil, vault.pending[review.id] == nil,
                      let result = pendingOutcomes.removeValue(forKey: row.id) {
                memberships[row.id] = result
            }
        }
        if !store.enabled {
            guard !members.isEmpty || localMembers.contains(where: { $0.current(in: verified) != nil }) else {
                if trackedRows.isEmpty { activationFailure = .changed }
                step = .resolving
                return
            }
            // A foreground edit while the offer was open cannot add an
            // unreviewed login to the record we are about to publish.
            let reviewed = localMembers + Array(members.values)
            guard store.accounts.allSatisfy({ member in
                reviewed.contains { $0.id == member.id && $0.join == member.join }
            }) else { activationFailure = .changed; step = .resolving; return }
            do {
                try await enableSync(base)
                guard store.enabled else { throw SyncFailure.changed }
                enabledHere = true
                record = store.vault?.remote?.record
            } catch {
                #if DEBUG
                store.recordActivationDiagnostic(error)
                #endif
                activationFailure = error as? SyncFailure ?? .unavailable
                step = .resolving
                return
            }
        }
        step = hasUnresolvedIssues ? .resolving : (enabledHere ? .backup : .completed)
    }

    func resume(for row: SyncEnrollmentAccountRow) -> SyncEnrollmentResume? {
        guard memberships[row.id] == .requiresRenewal, let deployment = row.verifiedServer,
              store.vault?.remote?.record == record else { return nil }
        return .init(login: row.selection, deployment: deployment, record: record, base: base, enabledHere: enabledHere)
    }

    func recoverFromInterruption() {
        currentRow = nil
        guard step == .enrolling else { return }
        for row in trackedRows where memberships[row.id] == nil {
            memberships[row.id] = .unavailable
        }
        step = hasUnresolvedIssues || !enabledHere ? .resolving : .backup
    }

    func finishResolution() {
        guard step == .resolving else { return }
        step = enabledHere ? .backup : .dismissed
    }

    func dismiss() { step = .dismissed }
}
#endif
