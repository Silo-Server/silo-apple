#if !os(tvOS)
import Foundation
import Observation

/// A saved profile set can outlive its last participating account. Use
/// the editor to rejoin it instead of overwriting it with a local profile.
struct SyncProfileChoices {
    let participants: [SyncAccount]
    let sources: [SyncAccount]
    let hasSavedProfiles: Bool

    init(target: SyncAccount, accounts: [SyncAccount], hasSavedProfiles: Bool,
         eligible: (SyncAccount) -> Bool) {
        let others = accounts.filter { $0.id != target.id }
        let sharing = others.filter { $0.consent == true }
        self.hasSavedProfiles = hasSavedProfiles
        participants = sharing
        let candidates = sharing.isEmpty && !hasSavedProfiles ? others : sharing
        sources = candidates.filter(eligible)
    }
}

enum SyncProfileLinkIssue: Error { case adultOnly, duplicateName }

/// Persist only hashed membership IDs. PINs, tokens, names and profile values
/// are held only by the open review or the existing encrypted list.
@MainActor @Observable
final class SyncProfileAttention {
    static let shared = SyncProfileAttention()
    private static let pendingKey = "sync.profile.pending"
    private var pending = Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? [])

    private init() {
        UserDefaults.standard.removeObject(forKey: "sync.profile.dismissed")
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
    var sourceAvatar: Data?
    var targetAvatar: Data?
    var confirmed = false
    var included: Set<String>
    var pinSource: String?

    var protected: [SyncAccount] {
        [source, target].filter(\.hasMainPIN).map(\.account)
    }

    var destinations: [SyncAccount] {
        [source.account, target.account] + participants.filter {
            $0.id != source.account.id && $0.id != target.account.id
        }
    }

    var fits: Bool {
        included.count <= (target.available ?? Int.max) &&
            source.items.count + extras.filter { $0.isLocal && included.contains($0.id) }.count <= 64
    }

    init(source: SyncProfiles, target: SyncProfiles, participants: [SyncAccount]) throws {
        if source.primary?["is_child"] as? Bool == true || target.primary?["is_child"] as? Bool == true {
            throw SyncProfileLinkIssue.adultOnly
        }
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
        guard !source.recoveredRestrictions else { throw SyncFailure.changed }
        // A lagging server cannot verify a PIN already present in the saved set.
        if !source.hasMainPIN && (main.requiresPINRecovery || main.mergeMap("pin")["set"] != nil) {
            throw SyncFailure.changed
        }
        self.source = source
        self.target = target
        self.participants = participants

        let names = Set(target.locals.filter { $0["is_primary"] as? Bool == false }.map { $0.profileName.lowercased() })
        guard !names.contains(main.profileName.lowercased()) else { throw SyncProfileLinkIssue.duplicateName }
        // A matching name on the other server is never permission to take
        // over an existing local profile. Leave that match to the editor.
        let shared = source.items.dropFirst().filter {
            source.selection.contains($0.sharedID) && !source.hidden.contains($0.sharedID) &&
                !target.hidden.contains($0.sharedID) && $0["is_child"] as? Bool == false &&
                $0.mergeMap("pin")["clear"] as? Bool == true && !$0.requiresPINRecovery &&
                !names.contains($0.profileName.lowercased())
        }.map { Extra(id: $0.sharedID, name: $0.profileName, isLocal: false) }
        // A profile in use elsewhere still needs explicit permission here.
        let local = source.active ? [] : source.locals.filter {
            $0["is_primary"] as? Bool == false && $0["is_child"] as? Bool == false &&
                $0["has_pin"] as? Bool == false && !names.contains($0.profileName.lowercased())
        }.map { Extra(id: $0.localID, name: $0.profileName, isLocal: true) }
        extras = shared + local
        included = []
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
    func isLeavingProfile(_ member: SyncAccount) -> Bool {
        vault?.departures?.values.contains { $0.account.id == member.id && $0.account.join == member.join } == true
    }

    func profileHasPendingEdits(_ account: SyncAccount) -> Bool {
        guard let entry = try? vault?.list.profileAccount(account) else { return false }
        return entry["profile_detach"] as? Bool == true ||
            (entry["profile_deletions"] as? [String: String])?.isEmpty == false
    }

    func profileNeedsAttention(_ account: SyncAccount) -> Bool {
        profileHasPendingEdits(account) || (account.consent == true &&
            (SyncProfileAttention.shared.contains(account) || SyncLibraryReminders.shared.contains(account)))
    }

    private var hasSavedProfiles: Bool {
        (try? vault?.list.mergeMap("profiles").mergeRows("items").isEmpty) == false
    }

    private func canStartSharing(_ member: SyncAccount, overview: SyncOverview) -> Bool {
        overview.canShare(member, store: self) && !profileHasPendingEdits(member) &&
            (member.consent != true || !SyncProfileAttention.shared.contains(member))
    }

    /// After the first link the saved set is the only starting profile.
    func firstProfileSources(overview: SyncOverview) -> [SyncAccount] {
        let members = accounts
        guard !hasSavedProfiles, !members.contains(where: { $0.consent == true }) else { return [] }
        let eligible = members.filter { canStartSharing($0, overview: overview) }
        return eligible.count >= 2 ? eligible : []
    }

    func profileChoices(for target: SyncAccount, overview: SyncOverview) -> SyncProfileChoices {
        SyncProfileChoices(target: target, accounts: accounts, hasSavedProfiles: hasSavedProfiles) { member in
            canStartSharing(member, overview: overview)
        }
    }

    func profileLink(from sources: [SyncAccount], to target: SyncAccount) async throws -> SyncProfileLink {
        try await refreshIfAvailable()
        let list = try profileList()
        let second = try await profileAPI(for: target)
        let receiving = try await second.read(list)
        for member in sources {
            try Task.checkCancellation()
            let first: SyncProfilesAPI
            let source: SyncProfiles
            var link: SyncProfileLink
            do {
                first = try await profileAPI(for: member)
                source = try await first.read(list, review: true)
                link = try SyncProfileLink(source: source, target: receiving,
                                           participants: accounts.filter { $0.consent == true })
            } catch is CancellationError { throw CancellationError() }
            catch let issue as SyncProfileLinkIssue { throw issue }
            catch {
                // Only accounts already in the same shared set are interchangeable.
                if member.consent == true && member.id != sources.last?.id { continue }
                throw error
            }
            if let primary = source.primary { link.sourceAvatar = await first.preview(primary) }
            if let primary = receiving.primary { link.targetAvatar = await second.preview(primary) }
            try Task.checkCancellation()
            try first.checkLogin()
            try second.checkLogin()
            return link
        }
        throw SyncFailure.changed
    }

    private func profileAPI(for target: SyncAccount) async throws -> SyncProfilesAPI {
        guard let current = verifiedAccounts.first(where: {
            $0.id == target.id && $0.join == target.join && $0.person == target.person &&
                $0.consent == target.consent && $0.displayLabel == target.displayLabel
        }), vault?.keyChecks?[target.id] != target.join, !isLeavingProfile(target),
           let login = try AccountStore.shared.accounts().first(where: {
            SyncProfilesAPI.matches($0, target: current, expectedLogin: nil) &&
                outstandingSignIn(for: current, verifiedLocalLogin: Self.matchServer($0) == current.server) == nil
        }) else { throw SyncFailure.changed }
        return try await SyncProfilesAPI.connect(current, expectedLogin: SyncLoginSelection(login))
    }

    /// The edited account may already have replaced its previous picture.
    /// Resolve that saved version only from a participating copy of the same profile.
    func savedPreview(_ item: SyncJSON, excluding target: SyncAccount, revision: Int) async -> Data? {
        let reference = item.mergeText("picture")
        guard reference.hasPrefix("sha256:"), !item.sharedID.isEmpty,
              let list = try? profileList(), (try? list.syncNumber("version")) == revision else { return nil }
        for other in verifiedAccounts where other.id != target.id && other.consent == true {
            if Task.isCancelled { return nil }
            guard let reader = try? await profileAPI(for: other), let held = try? await reader.read(list),
                  held.active, held.selection.contains(item.sharedID), !held.hidden.contains(item.sharedID),
                  let copy = held.members.first(where: {
                      $0.sharedID == item.sharedID && $0.mergeText("picture") == reference
                  }), let bytes = await reader.preview(copy), (try? reader.checkLogin()) != nil,
                  (try? profileList().syncNumber("version")) == revision else { continue }
            return bytes
        }
        return nil
    }

    /// Keep the main-profile proof in memory only. The chosen PIN must be
    /// entered again against its actual source after the final review.
    func verifyProfileLink(_ review: SyncProfiles, pin: String) async throws -> [String: String] {
        let api = try await profileAPI(for: review.account)
        let read = try await api.read(profileList())
        guard try read.isSameRead(as: review) else { throw SyncFailure.changed }
        return try await api.verifyMain(read, pin: pin)
    }

    func linkProfiles(_ draft: SyncProfileLink, proof: [String: [String: String]], selectedPIN: String) async throws -> [SyncAccount] {
        try await refresh()
        var verified = proof
        var logins = [String: SyncLoginSelection]()
        let list = try profileList()
        for shown in [draft.source, draft.target] {
            let api = try await profileAPI(for: shown.account)
            let read = try await api.read(list)
            let id = shown.account.id
            guard try read.isSameRead(as: shown), let login = api.expectedLogin else { throw SyncFailure.changed }
            // Without a PIN, the validated final read already has the login
            // and main profile needed for delivery. No earlier proof is needed.
            if draft.protected.isEmpty {
                guard !read.hasMainPIN else { throw SyncFailure.changed }
                verified[id] = try await api.verifyMain(read, pin: "")
            }
            guard verified[id]?["Authorization"] == api.headers["Authorization"],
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
        // The choice is saved. Keep each unfinished delivery visible even
        // after cancellation. Credentials stay scoped to the reviewed logins.
        let affected = draft.destinations
        for member in affected { SyncProfileAttention.shared.set(member, pending: true) }
        for member in affected {
            try Task.checkCancellation()
            do {
                try await syncProfiles(verifiedFor: member.id, verified: verified[member.id],
                    expectedLogin: logins[member.id], only: member)
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        return pendingProfileDeliveries(affected)
    }

    func pendingProfileDeliveries(_ waiting: [SyncAccount]) -> [SyncAccount] {
        let current = accounts
        return waiting.filter { member in
            guard SyncProfileAttention.shared.contains(member) else { return false }
            guard (try? Self.profileDestinations(in: current, only: member)) != nil else {
                // A changed person key needs its own review. Its attention
                // marker is shared by the join, so leave that marker intact.
                if !current.contains(where: { $0.id == member.id && $0.join == member.join && $0.consent == true }) {
                    SyncProfileAttention.shared.set(member, pending: false)
                }
                return false
            }
            return true
        }
    }
}
#endif
