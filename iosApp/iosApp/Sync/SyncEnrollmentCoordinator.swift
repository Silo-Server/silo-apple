#if !os(tvOS)
import Foundation
import Observation

@MainActor @Observable
final class SyncEnrollmentCoordinator {
    enum Entry: Equatable {
        case firstLogin(SyncLoginSelection), existingAccounts, addAccount(SyncLoginSelection), resume(SyncEnrollmentResume)
    }

    enum Step { case preparing, choosing, enrolling, resolving, backup, completed, dismissed }

    enum MembershipOutcome: Equatable {
        case enrolled, requiresPIN, requiresRenewal, keyConflict(SyncReplacement.Review)
        case unavailable, denied, changed, skipped
    }

    typealias ProfileOutcome = SyncEnrollmentProfileOutcome
    typealias Enroll = @MainActor (SyncEnrollmentAccountRow, String, SyncReplacement.Review?) async throws -> String?
    typealias ProfileChoice = @MainActor (SyncAccount, SyncLoginSelection, String) async throws -> ProfileOutcome
    typealias Separate = @MainActor (SyncAccount, SyncLoginSelection) async throws -> Void

    let entry: Entry
    let store: SyncStore
    let base: String
    private let enrollAccount: Enroll
    private let enableSync: @MainActor (String) async throws -> Void
    private let applyProfileChoice: ProfileChoice
    private let chooseSeparate: Separate
    let addPasskey: @MainActor () async throws -> Void

    var syncProfiles = true
    private(set) var plan: SyncEnrollmentPlan?
    private(set) var step: Step = .preparing
    private(set) var memberships = [String: MembershipOutcome]()
    private(set) var membershipFailures = [String: SyncFailure]()
    private(set) var profiles = [String: ProfileOutcome]()
    private(set) var activationFailure: SyncFailure?
    private(set) var enabledHere = false
    private(set) var currentRow: SyncEnrollmentAccountRow?
    private(set) var completedRows = 0
    private var members = [String: SyncJoinReview]()
    private var hadLocalAccounts = false

    var trackedRows: [SyncEnrollmentAccountRow] {
        plan?.rows.filter { ($0.eligible && $0.isSelected) || memberships[$0.id] == .enrolled } ?? []
    }

    var totalRows: Int {
        plan?.rows.filter { $0.eligible && $0.isSelected && memberships[$0.id] != .enrolled }.count ?? 0
    }

    var hasUnresolvedIssues: Bool {
        if activationFailure != nil { return true }
        return trackedRows.contains { row in
            memberships[row.id] != .enrolled || (profiles[row.id] != .synced && profiles[row.id] != .separate)
        }
    }

    var allMembershipsEnrolled: Bool {
        let rows = trackedRows
        guard activationFailure == nil, !rows.isEmpty else { return false }
        return rows.allSatisfy { memberships[$0.id] == .enrolled }
    }

    init(entry: Entry, store: SyncStore, base: String = SyncServices.selected.store,
         enrollAccount: Enroll? = nil, enableSync: (@MainActor (String) async throws -> Void)? = nil,
         applyProfileChoice: ProfileChoice? = nil, chooseSeparate: Separate? = nil,
         addPasskey: (@MainActor () async throws -> Void)? = nil) {
        self.entry = entry
        self.store = store
        self.base = base
        self.enrollAccount = enrollAccount ?? { row, pin, replacement in
            let selection = row.selection
            guard let login = try AccountStore.shared.account(row.id, onServer: selection.server),
                  selection.matches(login), login.origin == row.origin else { throw SyncFailure.changed }
            store.keyReview = replacement
            let scope = try await store.newSession(local: login, pin: pin, replacePersonKey: replacement != nil)
            guard let current = try AccountStore.shared.account(row.id, onServer: selection.server),
                  selection.matches(current), current.origin == row.origin else { throw SyncFailure.changed }
            try store.connected(current)
            return scope
        }
        self.enableSync = enableSync ?? { try await store.enable(at: $0) }
        self.applyProfileChoice = applyProfileChoice ?? { target, login, pin in
            if target.consent == true {
                return try await store.retryEnrollmentProfiles(target, pin: pin, expectedLogin: login)
            }
            let draft = try await store.profileReview(target, expectedLogin: login)
            guard draft.account.consent == nil else { throw SyncFailure.changed }
            switch SyncEnrollmentProfiles.prepareDefault(from: draft) {
            case .ready(let choice):
                return try await store.applyEnrollmentProfiles(choice, pin: pin, expectedLogin: login)
            case .review: return .reviewRequired
            case .unsupported: return .unsupported
            }
        }
        self.chooseSeparate = chooseSeparate ?? { try await store.chooseSeparate($0, pin: "", expectedLogin: $1) }
        self.addPasskey = addPasskey ?? { try await store.addPasskey() }
        if case .resume(let resume) = entry {
            syncProfiles = resume.syncProfiles
            enabledHere = resume.enabledHere
        }
    }

    func prepare(accounts: [Account], servers: [ServerEntry], activeID: String?) throws {
        guard step == .preparing, store.vault != nil else { throw SyncFailure.changed }
        let candidates: [Account]
        var restoredProfiles = [(Account, SyncAccount, ProfileOutcome?)]()
        switch entry {
        case .existingAccounts: candidates = accounts
        case .firstLogin(let selection), .addAccount(let selection):
            guard let login = accounts.first(where: selection.matches) else { throw SyncFailure.changed }
            candidates = [login]
        case .resume(let resume):
            guard let renewed = accounts.first(where: resume.login.matches) else { throw SyncFailure.changed }
            let rest = resume.remaining.compactMap { wanted in
                accounts.first { wanted.matches($0) && $0.id != renewed.id }
            }
            var seen = Set(([renewed] + rest).map(\.id))
            func restore(_ member: SyncAccount, outcome: ProfileOutcome?) {
                if let login = accounts.first(where: {
                    $0.serverUserId == member.account && member.contains($0.origin) &&
                        store.vault?.sessionEpochs?[member.id] == $0.epoch && seen.insert($0.id).inserted
                }) {
                    restoredProfiles.append((login, member, outcome))
                }
            }
            for member in resume.pendingProfiles(in: store.verifiedAccounts) {
                restore(member, outcome: nil)
            }
            for (member, outcome) in resume.pendingDeliveries(in: store.verifiedAccounts) {
                restore(member, outcome: outcome)
            }
            candidates = [renewed] + rest + restoredProfiles.map(\.0)
        }
        hadLocalAccounts = !store.accounts.isEmpty
        plan = SyncEnrollmentPlan(accounts: candidates, servers: servers, activeID: activeID, store: store)
        for (login, member, outcome) in restoredProfiles {
            members[login.id] = SyncJoinReview(member)
            memberships[login.id] = .enrolled
            if let outcome { profiles[login.id] = outcome }
        }
        step = .choosing
    }

    func select(_ id: String, included: Bool) {
        guard step == .choosing, let i = plan?.rows.firstIndex(where: { $0.id == id && $0.eligible }) else { return }
        plan?.rows[i].isSelected = included
    }

    func enroll() async {
        guard step == .choosing, let plan else { return }
        step = .enrolling
        completedRows = 0
        for row in plan.rows {
            guard !Task.isCancelled else { recoverFromInterruption(); return }
            if memberships[row.id] == .enrolled { continue }
            if row.eligible && row.isSelected {
                currentRow = row
                await attempt(row, pin: "", replacement: nil)
                completedRows += 1
            } else { memberships[row.id] = .skipped }
        }
        currentRow = nil
        await activate()
    }

    func retry(_ row: SyncEnrollmentAccountRow, pin: String = "", replacement: SyncReplacement.Review? = nil) async {
        guard step == .resolving, let current = trackedRows.first(where: { $0.selection == row.selection }) else { return }
        if let replacement {
            guard memberships[row.id] == .keyConflict(replacement), replacement.epoch == row.selection.epoch else { return }
        } else if case .keyConflict = memberships[row.id] { return }
        step = .enrolling
        currentRow = current
        let retryingProfiles = memberships[row.id] == .enrolled
        let previousProfile = retryingProfiles ? profiles[row.id] : nil
        if retryingProfiles { profiles[row.id] = nil }
        else { await attempt(current, pin: pin, replacement: replacement) }
        currentRow = nil
        await activate(pin: pin, for: row.id, retryingProfiles: retryingProfiles, previousProfile: previousProfile)
    }

    private func attempt(_ row: SyncEnrollmentAccountRow, pin: String, replacement: SyncReplacement.Review?) async {
        store.keyReview = nil
        let previousOutcome = memberships[row.id]
        let previousFailure = membershipFailures[row.id]
        membershipFailures[row.id] = nil
        defer { store.keyReview = nil }
        do {
            let scope = try await enrollAccount(row, pin, replacement)
            // Password-only servers return no scope. The saved session epoch,
            // address and user must still identify exactly this membership.
            guard let target = store.verifiedAccounts.first(where: { member in
                (scope == nil || member.id == scope) && member.account == row.selection.user &&
                    member.contains(row.origin) && (row.verifiedServer == nil || row.verifiedServer == member.server) &&
                    store.vault?.sessionEpochs?[member.id] == row.selection.epoch
            }) else { throw SyncFailure.changed }
            members[row.id] = SyncJoinReview(target)
            memberships[row.id] = .enrolled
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
            case .renewSignIn, .sessionCannotManageKeys, .providerRenewal: memberships[row.id] = .requiresRenewal
            case .personKeyConflict:
                if let review = store.keyReview, review.epoch == row.selection.epoch {
                    memberships[row.id] = .keyConflict(review)
                } else { memberships[row.id] = .changed }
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
    }

    func retryActivation() async {
        guard step == .resolving, activationFailure != nil else { return }
        step = .enrolling
        await activate()
    }

    private func activate(pin: String = "", for id: String? = nil, retryingProfiles: Bool = false,
                          previousProfile: ProfileOutcome? = nil) async {
        if Task.isCancelled {
            if retryingProfiles, let id, let previousProfile, profiles[id] == nil { profiles[id] = previousProfile }
            recoverFromInterruption()
            return
        }
        activationFailure = nil
        if !store.enabled {
            guard !members.isEmpty || (hadLocalAccounts && !store.accounts.isEmpty) else { step = .resolving; return }
            do {
                try await enableSync(base)
                guard store.enabled else { throw SyncFailure.changed }
                enabledHere = true
            } catch {
                #if DEBUG
                store.recordActivationDiagnostic(error)
                #endif
                activationFailure = error as? SyncFailure ?? .unavailable
                step = .resolving
                return
            }
        }
        for row in trackedRows where memberships[row.id] == .enrolled && profiles[row.id] == nil {
            if Task.isCancelled {
                if retryingProfiles, let id, let previousProfile, profiles[id] == nil { profiles[id] = previousProfile }
                recoverFromInterruption()
                return
            }
            guard let target = member(for: row) else { memberships[row.id] = .changed; continue }
            currentRow = row
            do {
                if target.consent == true && retryingProfiles && row.id == id {
                    profiles[row.id] = try await applyProfileChoice(target, row.selection, pin)
                } else if let consent = target.consent {
                    profiles[row.id] = consent ? .synced : .separate
                } else if syncProfiles {
                    profiles[row.id] = try await applyProfileChoice(target, row.selection, row.id == id ? pin : "")
                } else {
                    try await chooseSeparate(target, row.selection)
                    profiles[row.id] = .separate
                }
            } catch {
                #if DEBUG
                store.recordActivationDiagnostic(error)
                #endif
                if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) {
                    profiles[row.id] = (row.id == id ? previousProfile : nil) ?? .unavailable
                    recoverFromInterruption()
                    return
                }
                let committed = member(for: row)?.consent == true
                switch error as? SyncFailure {
                case .unsupported: profiles[row.id] = .unsupported
                case .profilePINRequired: profiles[row.id] = .requiresPIN
                case .changed, .identity, .server(409), .server(412), .server(422):
                    profiles[row.id] = committed ? .unavailable : .reviewRequired
                default: profiles[row.id] = .unavailable
                }
            }
        }
        currentRow = nil
        let needsReview = hasUnresolvedIssues
        step = needsReview ? .resolving : (enabledHere ? .backup : .completed)
    }

    func member(for row: SyncEnrollmentAccountRow) -> SyncAccount? {
        guard let account = members[row.id]?.current(in: store.verifiedAccounts),
              store.vault?.sessionEpochs?[account.id] == row.selection.epoch else { return nil }
        return account
    }

    func reviewed(_ row: SyncEnrollmentAccountRow, outcome: ProfileOutcome) {
        guard member(for: row) != nil else { memberships[row.id] = .changed; return }
        profiles[row.id] = outcome
    }

    func resume(for row: SyncEnrollmentAccountRow) -> SyncEnrollmentResume? {
        guard memberships[row.id] == .requiresRenewal else { return nil }
        let remaining = trackedRows.filter { $0.id != row.id && memberships[$0.id] != .enrolled }
        var pending = [String: String]()
        var deliveries = [String: SyncEnrollmentResume.PendingDelivery]()
        for row in trackedRows where profiles[row.id] != .synced && profiles[row.id] != .separate {
            guard let member = member(for: row) else { continue }
            if member.consent == nil {
                pending[member.id] = member.join
            } else if member.consent == true, let outcome = profiles[row.id] {
                deliveries[member.id] = .init(join: member.join, outcome: outcome)
            }
        }
        return .init(login: row.selection, remaining: remaining.map(\.selection), profiles: pending,
                     deliveries: deliveries, syncProfiles: syncProfiles, enabledHere: enabledHere)
    }

    /// Backgrounding after activation must never strand the sheet on `.enrolling`
    /// or drop the post-activation backup step. Mark any interrupted membership
    /// or profile work retryable so the user can finish it after unlocking.
    func recoverFromInterruption() {
        currentRow = nil
        guard step == .enrolling, enabledHere else { return }
        for row in trackedRows {
            if memberships[row.id] == nil {
                memberships[row.id] = .unavailable
            }
            if memberships[row.id] == .enrolled && profiles[row.id] == nil {
                profiles[row.id] = .unavailable
            }
        }
        step = hasUnresolvedIssues ? .resolving : .backup
    }

    func finishResolution() {
        guard step == .resolving else { return }
        step = enabledHere ? .backup : .dismissed
    }

    func dismiss() { step = .dismissed }
}
#endif
