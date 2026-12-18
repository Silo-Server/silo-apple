#if !os(tvOS)
import Foundation
import LocalAuthentication

enum SyncAccountMembershipStatus: Equatable {
    case synced, notSynced, needsAttention, needsSignIn, paired, publishing, addressOnly
}

/// Only the identity and next action live in the encrypted device vault.
/// Credentials, PINs and replacement approvals never enter this record.
struct SyncEnrollmentIssue: Codable, Equatable {
    enum Reason: String, Codable {
        case pin, renewal, conflict, offline, approval, denied, changed

        var label: LocalizedStringResource {
            switch self {
            case .pin: .siloSyncNeedsPIN
            case .renewal: .accountSignInAgain
            case .conflict: .siloSyncReviewSignIn
            case .offline: .siloSyncRestoreOffline
            case .approval: .siloSyncRestoreApproval
            case .denied: .siloSyncAccessDeclined
            case .changed: .siloSyncIdentityError
            }
        }
    }

    let login: SyncLoginSelection
    let deployment: String
    let reason: Reason
}

extension SyncStore {
    func enrollmentIssue(for login: Account) -> LocalizedStringResource? {
        guard let entry = ServerRegistry.shared.entry(with: login.serverId), entry.url == login.origin,
              let deployment = entry.verifiedServerId,
              let issue = vault?.enrollmentIssues?[login.id], issue.deployment == deployment,
              issue.login.matches(login) else { return nil }
        return issue.reason.label
    }
}

/// A sheet can outlive a session. Retain its identity and display fields only.
struct SyncEnrollmentAccountRow: Identifiable {
    let selection: SyncLoginSelection
    let username: String
    let origin: String
    let serverName: String
    let host: String?
    let verifiedServer: String?
    let priorJoin: String?
    let status: SyncAccountMembershipStatus
    let eligible: Bool
    var isSelected: Bool

    var id: String { selection.id }
    var groupID: String { verifiedServer.map { "server/" + $0 } ?? "local/" + selection.server }
}

struct SyncEnrollmentServerGroup: Identifiable {
    let id: String
    let displayName: String
    let host: String?
    let rows: [SyncEnrollmentAccountRow]
}

struct SyncEnrollmentPlan {
    var rows: [SyncEnrollmentAccountRow]
    var eligibleCount: Int { rows.filter(\.eligible).count }
    var selected: [SyncEnrollmentAccountRow] { rows.filter { $0.eligible && $0.isSelected } }

    var groups: [SyncEnrollmentServerGroup] {
        let grouped = Dictionary(grouping: rows, by: \.groupID)
        var seen = Set<String>()
        return rows.compactMap { row in
            guard seen.insert(row.groupID).inserted else { return nil }
            return SyncEnrollmentServerGroup(id: row.groupID, displayName: row.serverName,
                                             host: row.host, rows: grouped[row.groupID] ?? [])
        }
    }

    @MainActor
    static func membershipStatus(for login: Account, in store: SyncStore,
                                 verifiedServer: String?, members: [SyncAccount]? = nil) -> SyncAccountMembershipStatus {
        if login.tvOwner != nil { return .paired }
        guard login.isSignedIn else { return .needsSignIn }
        guard let user = login.serverUserId, !user.isEmpty, (try? SyncWireAddress.typed(login.origin)) != nil
        else { return .needsAttention }
        if let verifiedServer, store.vault?.pending[verifiedServer + "/" + user] != nil {
            return .publishing
        }
        guard let member = (members ?? store.accounts).first(where: { member in
            member.account == user && (verifiedServer.map { $0 == member.server } ?? member.contains(login.origin))
        }) else { return .notSynced }
        let restoration = store.vault?.restoration?[member.id]
        if store.vault?.unverified?[member.id] == member.join || store.vault?.keyChecks?[member.id] == member.join ||
            (restoration?.join == member.join && restoration?.status != .connected) {
            return .needsAttention
        }
        if store.vault?.publication != nil { return .publishing }
        if store.servers.contains(where: { $0["server_id"] as? String == member.server && $0["sign_in"] as? String == "password" }) {
            return .addressOnly
        }
        guard store.vault?.sessionEpochs?[member.id] == login.epoch else { return .needsAttention }
        return .synced
    }

    @MainActor
    init(accounts: [Account], servers: [ServerEntry], activeID: String?, store: SyncStore,
         reviewingLogin: Bool = false) {
        let entries = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let members = store.accounts
        let candidates = accounts.map { login -> SyncEnrollmentAccountRow in
            let entry = entries[login.serverId].flatMap { $0.url == login.origin ? $0 : nil }
            let deployment = ServerIdentity.usable(entry?.verifiedServerId)
            let status = Self.membershipStatus(for: login, in: store, verifiedServer: deployment, members: members)
            let url = URLComponents(string: login.origin)
            let host = url?.host.map { $0 + (url?.port.map { ":" + String($0) } ?? "") }
            let advertised = entry.flatMap { $0.displayName == $0.url ? nil : ServerIdentity.usable($0.displayName) }
            let name = advertised ?? host ?? login.origin
            let prior = members.first { $0.server == deployment && $0.account == login.serverUserId }
            // An explicit repair can review an existing identity. Bulk setup
            // must never preselect one, or reattempt a denied introduction.
            let repair = reviewingLogin && status == .needsAttention && prior.map { member in
                let restore = store.restoreStatus(for: member)
                return (restore == nil || restore == .connected || restore == .review) &&
                    (store.vault?.keyChecks?[member.id] == member.join || store.vault?.unverified?[member.id] == member.join)
            } == true
            let eligible = deployment != nil && (status == .notSynced || repair)
            return .init(selection: SyncLoginSelection(login),
                         username: ServerIdentity.usable(login.username) ?? login.serverUserId ?? "",
                         origin: login.origin, serverName: name, host: host == name ? nil : host, verifiedServer: deployment,
                         priorJoin: prior?.join, status: deployment == nil && status == .notSynced ? .needsAttention : status,
                         eligible: eligible, isSelected: eligible)
        }
        func precedes(_ a: SyncEnrollmentAccountRow, _ b: SyncEnrollmentAccountRow) -> Bool {
            if (a.id == activeID) != (b.id == activeID) { return a.id == activeID }
            return (a.serverName.lowercased(), a.groupID, a.username.lowercased(), a.id) <
                   (b.serverName.lowercased(), b.groupID, b.username.lowercased(), b.id)
        }
        // Prefer a usable personal session over an expired alias. Paired accounts
        // have separate ownership and must never stand in for a personal login.
        var seen = Set<[String]>()
        rows = candidates.sorted { a, b in
            if a.eligible != b.eligible { return a.eligible }
            return precedes(a, b)
        }.filter { row in
            guard let server = row.verifiedServer, let user = row.selection.user, !user.isEmpty,
                  row.status != .paired else { return true }
            return seen.insert([server, user]).inserted
        }.sorted(by: precedes)
    }
}

enum SyncLaunchOffer {
    static let offered = "silo.sync.launchOffer.v2"

    static func shouldOffer(offered: Bool, enabled: Bool, canCreate: Bool, child: Bool?, eligibleCount: Int) -> Bool {
        child == false && !enabled && canCreate && !offered && eligibleCount > 0
    }
}

@MainActor
enum SyncAuthPolicy {
    static func canBypassDeviceUnlockForFreshPasskey(store: SyncStore) -> Bool {
        canBypassDeviceUnlockForInitialEnrollment(store: store) && store.canReceiveDevice
    }

    static func canBypassDeviceUnlockForInitialEnrollment(store: SyncStore) -> Bool {
        store.vault != nil && !store.enabled && !store.hasPrivateData
    }

    static func canBypassSettingsUnlock(root: SyncDestination, pathEmpty: Bool, isRelayLink: Bool,
                                        hasResume: Bool, hasSelection: Bool, store: SyncStore) -> Bool {
        guard pathEmpty, !isRelayLink, !hasResume, !hasSelection, store.vault != nil, !store.enabled else { return false }
        if root == .join { return true }
        return (root == .settings || root == .options) && !store.hasPrivateData
    }

    static func unlock(locale: Locale) async throws {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            #if targetEnvironment(simulator)
            return
            #else
            throw SyncFailure.unavailable
            #endif
        }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: AppLanguage.string(.siloSyncUnlock, locale: locale)) else { throw CancellationError() }
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }
}
#endif
