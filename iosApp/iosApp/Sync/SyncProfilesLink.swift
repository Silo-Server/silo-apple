#if !os(tvOS)
import Foundation
import Observation

/// A suggestion identifies two memberships. It grants neither account access.
struct SyncProfileSuggestion: Identifiable {
    let source: SyncAccount
    let target: SyncAccount

    var id: String {
        let pair = [source, target].sorted { $0.id < $1.id }.map { [$0.id, $0.join] }
        return Data(SyncMerge.canonical(pair).utf8).syncHash.syncEncoded
    }

    static func match(in accounts: [SyncAccount], excluding dismissed: Set<String>) -> Self? {
        let linked = accounts.filter { $0.consent == true }
        let undecided = accounts.filter { $0.consent == nil }
        for source in linked.isEmpty ? undecided : linked {
            guard let name = ServerIdentity.usable(source.username), name != source.account else { continue }
            for target in undecided where source.server != target.server {
                guard target.username != target.account,
                      name.caseInsensitiveCompare(target.username) == .orderedSame else { continue }
                let pair = Self(source: source, target: target)
                if !dismissed.contains(pair.id) { return pair }
            }
        }
        return nil
    }

    @MainActor static func candidate(in accounts: [SyncAccount]) -> Self? {
        guard accounts.count > 1, let logins = try? AccountStore.shared.accounts() else { return nil }
        let eligible = accounts.filter { account in
            logins.contains { SyncProfilesAPI.matches($0, target: account, expectedLogin: nil) }
        }
        let active = AuthService.shared.openAccount
        let preferred = eligible.first { account in
            active.map { SyncProfilesAPI.matches($0, target: account, expectedLogin: nil) } == true
        }
        let ordered = preferred.map { first in [first] + eligible.filter { $0.id != first.id } } ?? eligible
        return match(in: ordered, excluding: SyncProfileAttention.shared.dismissed)
    }
}

/// Persist only hashed membership IDs. PINs, tokens, names and profile values
/// are held only by the open review or the existing encrypted list.
@MainActor @Observable
final class SyncProfileAttention {
    static let shared = SyncProfileAttention()
    private static let pendingKey = "sync.profile.pending"
    private static let dismissedKey = "sync.profile.dismissed"
    private(set) var dismissed = Set(UserDefaults.standard.stringArray(forKey: dismissedKey) ?? [])
    private var pending = Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? [])

    func dismiss(_ pair: SyncProfileSuggestion) {
        guard dismissed.insert(pair.id).inserted else { return }
        UserDefaults.standard.set(dismissed.sorted(), forKey: Self.dismissedKey)
    }

    private func scope(_ account: SyncAccount) -> String {
        Data(SyncMerge.canonical([account.id, account.join]).utf8).syncHash.syncEncoded
    }

    func contains(_ account: SyncAccount) -> Bool { pending.contains(scope(account)) }

    func set(_ account: SyncAccount, pending value: Bool) {
        let key = scope(account)
        guard pending.contains(key) != value else { return }
        if value { pending.insert(key) } else { pending.remove(key) }
        UserDefaults.standard.set(pending.sorted(), forKey: Self.pendingKey)
    }
}

extension SyncProfiles {
    var primary: SyncJSON? {
        active ? members.first : locals.first { $0["is_primary"] as? Bool == true }
    }

    var hasMainPIN: Bool { primary?["has_pin"] as? Bool == true }

    func isSameRead(as other: Self) throws -> Bool {
        guard loginEpoch != nil, loginEpoch == other.loginEpoch, account.id == other.account.id,
              account.join == other.account.join, account.person == other.account.person,
              account.consent == other.account.consent, account.displayLabel == other.account.displayLabel,
              revision == other.revision, excluded == other.excluded, skippedSettings == other.skippedSettings
        else { return false }
        return try held.syncData == other.held.syncData && entry.syncData == other.entry.syncData &&
            profiles.syncData == other.profiles.syncData
    }
}

/// Both reads must refer to the same sealed list revision. No server write
/// happens when opening, editing, or leaving this draft.
struct SyncProfileLink {
    struct Extra: Identifiable {
        let id: String
        let name: String
        let isLocal: Bool
    }

    let source: SyncProfiles
    let target: SyncProfiles
    let extras: [Extra]
    let participants: [SyncAccount]
    var sourceAvatar: String?
    var targetAvatar: String?
    var confirmed: Bool
    var included: Set<String>
    var pinSource: String?

    var protected: [SyncAccount] {
        [source, target].filter(\.hasMainPIN).map(\.account)
    }

    var fits: Bool {
        included.count <= (target.available ?? Int.max) &&
            source.items.count + extras.filter { $0.isLocal && included.contains($0.id) }.count <= 64
    }

    init(source: SyncProfiles, target: SyncProfiles, participants: [SyncAccount], suggested: Bool,
         personalLocalID: String? = nil) throws {
        guard source.account.id != target.account.id, source.revision == target.revision,
              source.active == (source.account.consent == true), !target.active, target.account.consent != true,
              !source.disconnect, !target.disconnect, source.pending.isEmpty, target.pending.isEmpty,
              source.edits.isEmpty, target.edits.isEmpty, !source.needsEditDecision, !target.needsEditDecision,
              let primary = source.primary, primary["is_child"] as? Bool == false,
              let other = target.primary, other["is_child"] as? Bool == false,
              let main = source.items.first, main["is_child"] as? Bool == false,
              !source.hidden.contains(source.main), !target.hidden.contains(source.main),
              !source.main.isEmpty, source.selection.contains(source.main),
              source.active ? source.main == primary.sharedID :
                (source.profiles.mergeRows("items").isEmpty && source.matches[source.main] == primary.localID)
        else { throw SyncFailure.changed }
        self.source = source
        self.target = target
        self.participants = participants
        self.confirmed = suggested

        let names = Set(target.locals.filter { $0["is_primary"] as? Bool == false }.map { $0.profileName.lowercased() })
        guard !names.contains(main.profileName.lowercased()) else { throw SyncFailure.server(422) }
        // A matching name on the other server is never permission to take
        // over an existing local profile. Leave that match to the editor.
        let shared = source.items.dropFirst().filter {
            source.selection.contains($0.sharedID) && !source.hidden.contains($0.sharedID) &&
                !target.hidden.contains($0.sharedID) && $0["is_child"] as? Bool == false &&
                $0.mergeMap("pin")["clear"] as? Bool == true && !$0.requiresPINRecovery &&
                !names.contains($0.profileName.lowercased())
        }.map { Extra(id: $0.sharedID, name: $0.profileName, isLocal: false) }
        // An adult household member isn't necessarily the account holder.
        // Only a remembered personal profile or an existing selection starts on.
        let local = source.active ? [] : source.locals.filter {
            $0["is_primary"] as? Bool == false && $0["is_child"] as? Bool == false &&
                $0["has_pin"] as? Bool == false && !names.contains($0.profileName.lowercased())
        }.map { Extra(id: $0.localID, name: $0.profileName, isLocal: true) }
        extras = shared + local
        included = Set(extras.filter { !$0.isLocal || $0.id == personalLocalID }
            .prefix(target.available ?? Int.max).map(\.id))
        let protected = [source, target].filter(\.hasMainPIN)
        pinSource = protected.count == 1 ? protected.first?.account.id : nil
    }

    /// Prepare both memberships in a single conditional list update. Never
    /// assign an additional local profile by name or widen a prior selection.
    func commit(to list: inout SyncJSON, verifiedPIN: String?) throws {
        guard confirmed, fits, included.isSubset(of: Set(extras.map(\.id))),
              try list.syncNumber("version") == source.revision,
              try list.mergeMap("profiles").syncData == source.profiles.syncData,
              try list.profileAccount(source.account).syncData == source.entry.syncData,
              try list.profileAccount(target.account).syncData == target.entry.syncData,
              let main = target.primary else { throw SyncFailure.changed }
        var original = source
        if !protected.isEmpty {
            guard protected.contains(where: { $0.id == pinSource }), let verifiedPIN,
                  SyncProfiles.validPIN(verifiedPIN) else { throw SyncFailure.profilePINRequired }
            original.items[0].setSharedPIN(["set": verifiedPIN])
        } else {
            guard verifiedPIN == nil, !original.items[0].requiresPINRecovery,
                  original.items[0].mergeMap("pin")["set"] == nil else { throw SyncFailure.profilePINRequired }
        }
        if !original.active {
            original.followAll = false
            original.bringing = Set(extras.filter { $0.isLocal && included.contains($0.id) }.map(\.id))
        }
        try original.prepareChoice()
        var proposed = list
        try original.commit(to: &proposed)
        var receiving = try SyncProfiles(account: target.account, list: proposed, held: target.held,
                                         excluded: target.excluded, review: false)
        receiving.matches = [receiving.main: main.localID]
        receiving.followAll = false
        receiving.selection = Set([receiving.main])
        for extra in extras where included.contains(extra.id) {
            let id = extra.isLocal ? original.matches.first(where: { $0.value == extra.id })?.key : extra.id
            guard let id, id != receiving.main else { throw SyncFailure.changed }
            receiving.selection.insert(id)
        }
        try receiving.prepareChoice()
        try proposed.replaceProfileAccount(target.account, receiving.entry)
        var set = proposed.mergeMap("profiles")
        set["version"] = max(try set.syncNumber("version"), receiving.base + 1)
        proposed["profiles"] = set
        list = proposed
    }
}

extension SyncStore {
    func profileLink(_ pair: SyncProfileSuggestion, suggested: Bool) async throws -> SyncProfileLink {
        try await refreshIfAvailable()
        let list = try profileList()
        let first = try await profileAPI(for: pair.source)
        let source = try await first.read(list, review: true)
        let second = try await profileAPI(for: pair.target)
        let target = try await second.read(list)
        try first.checkLogin()
        let remembered = ProfileLaunchPreferences.shared.rememberedProfile(forAccount: first.expectedLogin?.id)
        let personal = remembered?.accountEpoch == first.loginEpoch?.uuidString ? remembered?.profileID : nil
        var link = try SyncProfileLink(source: source, target: target,
            participants: accounts.filter { $0.consent == true }, suggested: suggested, personalLocalID: personal)
        link.sourceAvatar = await first.primaryAvatar(source)
        link.targetAvatar = await second.primaryAvatar(target)
        try Task.checkCancellation()
        try first.checkLogin()
        try second.checkLogin()
        return link
    }

    private func profileAPI(for target: SyncAccount) async throws -> SyncProfilesAPI {
        guard let current = verifiedAccounts.first(where: {
            $0.id == target.id && $0.join == target.join && $0.person == target.person &&
                $0.consent == target.consent && $0.displayLabel == target.displayLabel
        }), vault?.keyChecks?[target.id] != target.join, vault?.departures?[target.id] == nil,
           let login = try AccountStore.shared.accounts().first(where: {
            SyncProfilesAPI.matches($0, target: current, expectedLogin: nil) &&
                outstandingSignIn(for: current, verifiedLocalLogin: Self.matchServer($0) == current.server) == nil
        }) else { throw SyncFailure.changed }
        return try await SyncProfilesAPI.connect(current, expectedLogin: SyncLoginSelection(login))
    }

    /// Keep the main-profile proof in memory only. The chosen PIN must be
    /// entered again against its actual source after the final review.
    func verifyProfileLink(_ review: SyncProfiles, pin: String) async throws -> [String: String] {
        let api = try await profileAPI(for: review.account)
        let read = try await api.read(profileList())
        guard try read.isSameRead(as: review) else { throw SyncFailure.changed }
        return try await api.verifyMain(read, pin: pin)
    }

    func linkProfiles(_ draft: SyncProfileLink, proof: [String: [String: String]], selectedPIN: String) async throws {
        try await refresh()
        var verified = proof
        var logins = [String: SyncLoginSelection]()
        let list = try profileList()
        for shown in [draft.source, draft.target] {
            let api = try await profileAPI(for: shown.account)
            let read = try await api.read(list)
            let id = shown.account.id
            guard try read.isSameRead(as: shown), let login = api.expectedLogin,
                  verified[id]?["Authorization"] == api.headers["Authorization"],
                  verified[id]?["X-Profile-Id"] == read.primary?.localID,
                  !read.hasMainPIN || verified[id]?["X-Profile-Token"] != nil else { throw SyncFailure.changed }
            if id == draft.pinSource {
                guard read.hasMainPIN else { throw SyncFailure.changed }
                verified[id] = try await api.verifyMain(read, pin: selectedPIN)
            }
            logins[id] = login
        }
        try Task.checkCancellation()
        try await edit { current, _ in
            for login in logins.values {
                guard let account = try AccountStore.shared.account(login.id, onServer: login.server),
                      login.matches(account) else { throw SyncFailure.changed }
            }
            try draft.commit(to: &current, verifiedPIN: draft.pinSource == nil ? nil : selectedPIN)
            return [:]
        }
        // If one server goes offline now, the encrypted list still carries
        // both choices. Attempt both destinations and leave each retry visible.
        let accounts = [draft.source.account, draft.target.account]
        for account in accounts { SyncProfileAttention.shared.set(account, pending: true) }
        var failed = false
        for account in accounts {
            try Task.checkCancellation()
            do {
                try await syncProfiles(verifiedFor: account.id, verified: verified[account.id],
                    expectedLogin: logins[account.id], only: account)
            } catch is CancellationError { throw CancellationError() }
            catch { failed = true }
        }
        if failed { throw SyncFailure.unavailable }
    }
}
#endif
