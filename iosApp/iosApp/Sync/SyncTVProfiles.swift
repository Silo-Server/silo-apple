import Foundation

/// A pairing owns only the sign-ins that it established. A later manual
/// sign-in to the same user on the same server is a different session.
struct SyncTVMember: Equatable, Sendable {
    let owner: String
    let server: String
    let account: String
    let epoch: UUID
    let origin: String
    let username: String
    let scope: SyncTVSlot.Scope

    static func members(slots: [SyncTVSlot], local: [String: [SyncTVSlot.Saved]] = [:], accounts: [Account]) -> [Self] {
        var members = [Self]()
        let hosted = slots.map { slot in (slot.id, slot.sessions.filter { !slot.removed.contains($0.scope) }) }
        for (owner, sessions) in hosted + local.map({ ($0.key, $0.value) }) {
            for saved in sessions {
                guard let row = accounts.first(where: {
                    $0.isSignedIn && $0.serverId == saved.server && $0.localAccountId == saved.account &&
                    $0.epoch == saved.epoch && $0.serverUserId == saved.scope.account
                }) else { continue }
                members.append(Self(owner: owner, server: saved.server, account: saved.account,
                                    epoch: saved.epoch, origin: row.origin, username: ServerIdentity.usable(row.username) ?? saved.scope.account,
                                    scope: saved.scope))
            }
        }
        let groups = Dictionary(grouping: members, by: \.account)
        return members.filter { groups[$0.account]?.count == 1 }
    }
}

struct SyncTVFace: Identifiable, Sendable {
    struct Link: Equatable, Sendable {
        let member: SyncTVMember
        let profile: UserProfile
        let syncID: UUID?
        let updated: Date

        var id: String {
            if let syncID { return "shared/\(member.owner)/\(syncID)" }
            return "local/\(member.account)/\(profile.id)"
        }

        func matches(_ other: Link) -> Bool {
            member == other.member && profile.id == other.profile.id && syncID == other.syncID &&
                profile.hasPin == other.profile.hasPin && updated == other.updated
        }
    }

    let id: String
    var links: [Link]

    static func grouped(_ links: [Link]) -> [Self] {
        var result = [Self]()
        for link in links {
            if let i = result.firstIndex(where: { $0.id == link.id }) {
                result[i].links.append(link)
            } else {
                result.append(Self(id: link.id, links: [link]))
            }
        }
        return result
    }

    /// Check each account once per user submission. Only successful replies
    /// belong to this choice; no account may borrow a sibling's PIN proof.
    @MainActor func authorize(_ check: @escaping @MainActor (Link) async throws -> String?) async throws -> [String: Selection] {
        guard let primary = links.first else { throw SyncFailure.changed }
        let tasks = links.map { link in Task { try await check(link) } }
        defer { tasks.forEach { $0.cancel() } }
        var accepted = [String: Selection]()
        for (link, task) in zip(links, tasks) {
            do {
                let token = try await task.value
                guard !link.profile.hasPin || token?.isEmpty == false else { throw ProfileTransitionError.missingPINProof }
                accepted[link.member.account] = Selection(link: link, proof: token)
            } catch {
                if link == primary { throw error }
            }
        }
        return accepted
    }

    struct Selection: Sendable {
        let link: Link
        let proof: String?

        @MainActor
        func open(
            attempt: PairedProfileAttempt,
            activate: @MainActor (Self, PairedProfileAttempt) async throws -> Void,
            onCurrent: @MainActor () -> Void = {}
        ) async throws -> UserProfile {
            try Task.checkCancellation()
            guard attempt.isCurrent else { throw SyncFailure.changed }
            try await activate(self, attempt)
            // TokenStore fences the write against lock. Once activation succeeds,
            // a lock during cleanup only prevents publishing the old visit's proofs.
            if attempt.isCurrent { onCurrent() }
            return link.profile
        }
    }

    var accountLabel: String {
        let member = links[0].member
        if links.count > 1 { return member.username }
        let host = URL(string: member.origin)?.host ?? member.origin
        return member.username + " · " + host
    }

    var tile: UserProfile {
        let profile = links[0].profile
        // No remote artwork from one account resolves against another origin.
        return UserProfile(id: id, name: profile.name,
                           avatarEmoji: profile.avatarEmoji, hasPin: links.contains { $0.profile.hasPin },
                           isChild: profile.isChild)
    }
}

#if os(tvOS)
@MainActor
final class SyncTVProfiles {
    static let shared = SyncTVProfiles()
    typealias Link = SyncTVFace.Link

    typealias Selection = SyncTVFace.Selection

    private var selected = [String: Selection]()
    private var generation = PairedProfileAttempt()
    private var loadID = UUID()

    private struct Prior {
        let remembered: RememberedProfile?
        let proof: String?
    }

    func lock() {
        generation.invalidate()
        generation = PairedProfileAttempt()
        selected.removeAll()
    }

    private func headers(_ member: SyncTVMember) async throws -> [String: String] {
        let bearer = await HTTPClient.shared.freshAccessToken(serverId: member.server, localAccountId: member.account)
        guard let token = bearer.token,
              try SyncTVInboxes.shared.profileMembers().contains(member),
              try AccountStore.shared.account(member.account, onServer: member.server)?.accessToken == token
        else { throw SyncFailure.changed }
        return ["Authorization": "Bearer " + token]
    }

    /// Only the ordinary household endpoint is available to the TV. Reject
    /// partial lists and duplicate IDs before interpreting a missing row.
    private func read(_ member: SyncTVMember) async throws -> [Link] {
        let transport = try SyncTransport(member.origin)
        let auth = try await headers(member)
        let data = try await transport.request("GET", "/api/v2/profiles", headers: auth)
        let collection = try HTTPClient.makeJSONDecoder(artworkServerURL: URL(string: member.origin))
            .decode(APIv2ProfileCollection.self, from: data.syncData)
        let rows = try collection.completeItems()
        let shared = rows.compactMap(\.syncId)
        guard Set(rows.map(\.id)).count == rows.count, Set(shared).count == shared.count,
              try SyncTVInboxes.shared.profileMembers().contains(member) else { throw SyncFailure.changed }
        return rows.map { Link(member: member, profile: $0.asUserProfile, syncID: $0.syncId, updated: $0.updatedAt) }
    }

    func load(active: Account) async throws -> (faces: [SyncTVFace], offline: [String], local: [UserProfile])? {
        let members = try SyncTVInboxes.shared.profileMembers()
        guard let current = members.first(where: { $0.account == active.id && $0.epoch == active.epoch }) else { return nil }
        let ordered = [current] + members.filter { $0 != current }
        let tokenStore = TokenStore.shared
        let attempt = UUID()
        loadID = attempt
        let selection = generation
        let revision = tokenStore.selectionRevision
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(), auth.account.localAccountId == current.account,
              let profileGeneration = await tokenStore.profileSelectionGeneration(matchingIdentityOf: auth)
        else { throw SyncFailure.changed }
        func stillCurrent() -> Bool {
            !Task.isCancelled && attempt == loadID && selection.isCurrent &&
                revision == tokenStore.selectionRevision && AuthService.shared.activeAccount?.epoch == active.epoch
        }
        guard stillCurrent() else { throw SyncFailure.changed }
        let prior = try ordered.map { member in
            Prior(remembered: ProfileLaunchPreferences.shared.rememberedProfile(forAccount: member.account),
                  proof: try AccountStore.shared.checkedProfileToken(for: member.account, onServer: member.server))
        }
        let tasks = ordered.map { member in Task { try await self.read(member) } }
        defer { tasks.forEach { $0.cancel() } }
        var offline = [String]()
        var links = [Link]()
        for (index, member) in ordered.enumerated() {
            try Task.checkCancellation()
            let result = try? await tasks[index].value
            guard stillCurrent(), try SyncTVInboxes.shared.profileMembers().contains(member) else { throw SyncFailure.changed }
            if let fresh = result {
                links += fresh
                await reconcile(member, fresh, prior: prior[index], auth: auth,
                                profileGeneration: profileGeneration, revision: revision)
            } else {
                selected[member.account] = nil
                offline.append(URL(string: member.origin)?.host ?? member.origin)
            }
        }
        try Task.checkCancellation()
        guard stillCurrent(),
              Set(try SyncTVInboxes.shared.profileMembers().map(\.epoch)) == Set(members.map(\.epoch))
        else { throw SyncFailure.changed }
        return (SyncTVFace.grouped(links), offline, links.filter { $0.member == current }.map(\.profile))
    }

    func refreshOpenSession() async {
        guard let active = AuthService.shared.activeAccount, AuthService.shared.profileId != nil,
              !(await TokenStore.shared.hasTemporaryScope()) else { return }
        _ = try? await load(active: active)
    }

    private func reconcile(_ member: SyncTVMember, _ rows: [Link], prior: Prior,
                           auth: CapturedOrdinaryRequestAuth, profileGeneration: UUID, revision: UUID) async {
        if let held = selected[member.account], !rows.contains(where: { held.link.matches($0) }) {
            selected[member.account] = nil
        }
        let preferences = ProfileLaunchPreferences.shared
        if auth.account.localAccountId == member.account, let id = auth.profileId {
            guard prior.proof == auth.profileToken,
                  !rows.contains(where: { $0.profile.id == id && (!$0.profile.hasPin || auth.profileToken != nil) })
            else { return }
            await AuthService.shared.recoverFromInvalidProfile(expectedProfileID: id, expectedProfileSelection: profileGeneration)
        } else if let remembered = prior.remembered,
                  !rows.contains(where: { $0.profile.id == remembered.profileID && $0.profile.hasPin == remembered.requiredPINAtSelection }) {
            await TokenStore.shared.forgetInvalidProfile(remembered, account: member.account, server: member.server,
                                                         epoch: member.epoch, proof: prior.proof, revision: revision,
                                                         preferences: preferences)
        }
    }

    private func verify(_ link: Link, pin: String?, attempt: PairedProfileAttempt) async throws -> String? {
        let current = try await read(link.member)
        guard current.contains(where: { link.matches($0) }) else { throw SyncFailure.changed }
        try Task.checkCancellation()
        guard link.profile.hasPin else { return nil }
        guard let pin, pin.count == ProfilePIN.length, ProfilePIN.sanitized(pin) == pin,
              link.profile.id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
        else { throw ProfileTransitionError.missingPINProof }
        let transport = try SyncTransport(link.member.origin)
        let auth = try await headers(link.member)
        guard attempt.isCurrent, !Task.isCancelled else { throw CancellationError() }
        do {
            let response = try await transport.request("POST", "/api/v2/profiles/\(link.profile.id)/verify-pin",
                                                       headers: auth, body: ["pin": pin])
            let result = try HTTPClient.makeJSONDecoder().decode(VerifyPinResponse.self, from: response.syncData)
            guard result.valid else { throw ProfileTransitionError.incorrectPIN }
            guard let proof = result.profileToken, !proof.isEmpty else { throw ProfileTransitionError.missingPINProof }
            return proof
        } catch SyncFailure.server(429) {
            throw ProfileTransitionError.pinLockedOut(retryAfter: nil)
        }
    }

    func select(_ face: SyncTVFace, pin: String?) async throws -> UserProfile {
        lock()
        let attempt = generation
        guard let initial = await TokenStore.shared.refreshAccountIdentity(), initial.localAccountId != nil,
              let first = face.links.first, attempt.isCurrent else { throw SyncFailure.changed }
        let accepted = try await face.authorize { link in
            try Task.checkCancellation()
            guard attempt.isCurrent else { throw CancellationError() }
            return try await self.verify(link, pin: pin, attempt: attempt)
        }
        try Task.checkCancellation()
        guard await TokenStore.shared.refreshAccountIdentity() == initial, attempt.isCurrent else { throw SyncFailure.changed }
        // A rejected primary cannot be unlocked by a second server with an older PIN.
        guard let choice = accepted[first.member.account] else { throw SyncFailure.changed }
        let target = choice.link.member
        guard try SyncTVInboxes.shared.profileMembers().contains(target) else { throw SyncFailure.changed }
        try await AccountSessions.switchTo(account: target.account, onServer: target.server)
        guard try SyncTVInboxes.shared.profileMembers().contains(target) else { throw SyncFailure.changed }
        return try await choice.open(attempt: attempt, activate: AuthService.shared.activatePairedProfile) {
            selected = accepted
            MarqueeScene.shared.showActiveServer()
        }
    }

    func prepareToSwitch() {
        guard let active = AuthService.shared.activeAccount,
              let held = selected[active.id], held.link.member.epoch == active.epoch,
              held.link.profile.id == AuthService.shared.profileId else {
            lock()
            return
        }
    }

    /// Change Account can use only a proof for that exact profile revision,
    /// issued during the current visit. A failed check falls back to the picker.
    func resume(account: String, server: String) async -> Bool {
        guard let held = selected[account], held.link.member.server == server else { return false }
        let attempt = generation
        guard let rows = try? await read(held.link.member),
              rows.contains(where: { held.link.matches($0) }),
              attempt.isCurrent, selected[account]?.link == held.link else {
            if attempt.isCurrent { selected[account] = nil }
            return false
        }
        do {
            _ = try await held.open(attempt: attempt, activate: AuthService.shared.activatePairedProfile)
            return true
        } catch {
            if attempt.isCurrent { selected[account] = nil }
            return false
        }
    }
}
#endif
