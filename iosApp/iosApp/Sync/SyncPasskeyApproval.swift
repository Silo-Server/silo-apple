#if !os(tvOS)
import Foundation

/// A passkey can be used at several servers. Each sees an independent key
/// and tag. Only the phone sees the credential ID and the passkey PRF output.
struct SyncPasskeyApproval {
    struct Binding {
        let server: String
        let personKeyID: String
        let tag: String
        fileprivate let context: String

        init(server: String, account: String, personKeyID: String, credential: Data) throws {
            guard !server.isEmpty, !account.isEmpty, (1...1023).contains(credential.count) else { throw SyncFailure.malformed }
            _ = try Data(syncEncoded: personKeyID, length: 16)
            self.server = server
            self.personKeyID = personKeyID
            context = Data(server.utf8).syncEncoded + "." + Data(account.utf8).syncEncoded + "." + personKeyID
            tag = (Data("silo-sync-v2.admin.tag.\(context).".utf8) + credential).syncHash.syncEncoded
        }

        init(_ account: SyncAccount, credential: Data) throws {
            guard let kid = account.personKeyID, account.person != nil else { throw SyncFailure.changed }
            try self.init(server: account.server, account: account.account, personKeyID: kid, credential: credential)
        }

        func body(key: Data?) -> SyncJSON {
            var body: SyncJSON = ["person_key_id": personKeyID, "tag": tag]
            body["key"] = key?.syncEncoded
            return body
        }

        func input(purpose: String, device: Data, challenge: Data, reply: Data) throws -> Data {
            guard ["introduce", "sign-in"].contains(purpose), device.count == 32,
                  challenge.count == 32, reply.count == 1184 else { throw SyncFailure.malformed }
            let prefix = "silo-sync-v2.admin.approve.\(purpose).\(context)."
            return Data((prefix + device.syncEncoded + "." + challenge.syncEncoded + "." + reply.syncEncoded).utf8)
        }
    }

    struct Signer {
        let binding: Binding
        let key: SyncSigningKey

        init(binding: Binding, record: Data, secret: Data) throws {
            guard record.count == 16, secret.count == 32 else { throw SyncFailure.malformed }
            self.binding = binding
            let seed = SyncCrypto.derive(secret, record, "silo-sync-v2.admin.sign." + binding.context)
            key = try SyncSigningKey(seed: seed)
        }

        func proof(purpose: String, device: Data, challenge: Data, reply: Data) throws -> SyncJSON {
            let input = try binding.input(purpose: purpose, device: device, challenge: challenge, reply: reply)
            return try ["tag": binding.tag, "sig": key.sign(input).syncEncoded]
        }
    }

    static func supported(_ capability: SyncJSON) -> Bool {
        guard capability["protocol"] as? String == "silo-sync-v2",
              let suites = capability["signature_suites"] as? [String] else { return false }
        return suites.contains("ML-DSA-44-SHA256-KID") && suites.contains("ML-DSA-44-PASSKEY-APPROVAL-V1")
    }

    // Never put these signers into SyncVault. Limit them to the memberships
    // present when this credential opened the list on this installation.
    let deadline: ContinuousClock.Instant
    private let device: String
    private let record: Data
    private let tokenHash: Data
    private let credentialID: String
    private let grants: [String: (join: String, signer: Signer)]

    init(vault: SyncVault, record: Data, credential: Data, secret: Data, deadline: ContinuousClock.Instant) throws {
        guard let remote = vault.remote, remote.record == record else { throw SyncFailure.changed }
        self.deadline = deadline
        self.record = record
        device = vault.id
        tokenHash = remote.token.syncHash
        credentialID = credential.syncEncoded
        var entries = [String: (String, Signer)]()
        for member in try SyncAccount.all(vault.list.syncObjects("servers"))
            where member.role == "admin" && member.person != nil && vault.restoration?[member.id]?.join == member.join {
            let binding = try Binding(member, credential: credential)
            entries[member.id] = (member.join, try Signer(binding: binding, record: record, secret: secret))
        }
        grants = entries
    }

    func signer(for account: SyncAccount, in vault: SyncVault, now: ContinuousClock.Instant = .now) throws -> Signer? {
        guard now < deadline, vault.id == device, vault.remote?.record == record,
              vault.remote?.token.syncHash == tokenHash, vault.uncertainDelete == nil,
              let grant = grants[account.id], grant.join == account.join,
              grant.signer.binding.personKeyID == account.personKeyID, account.person != nil,
              vault.sessionEpochs?[account.id] == nil, vault.unverified?[account.id] != account.join,
              vault.keyChecks?[account.id] != account.join, vault.departures?[account.id] == nil,
              let attempt = vault.restoration?[account.id], attempt.join == account.join,
              attempt.status.canRetry,
              vault.skippedOpeners?.contains("passkey/" + credentialID) != true,
              try vault.list.syncObjects("openers").contains(where: {
                  $0["type"] as? String == "passkey" && $0["id"] as? String == credentialID
              }) else { return nil }
        return grant.signer
    }
}

extension SyncVault {
    // Remember which admin memberships still need a real passkey verification
    // on this installation. Never upload this state or retain the PRF for later.
    mutating func reconcilePasskeyApprovals(in next: SyncJSON, remote: Remote?) throws {
        guard let remote, remote.record == self.remote?.record, remote.store == self.remote?.store else {
            pendingPasskeyApprovals = nil
            pendingAdminCredential = nil
            pendingIntroductions = nil
            return
        }
        if let attempts = pendingIntroductions, !attempts.isEmpty {
            let accounts = try SyncAccount.all(next.syncObjects("servers"))
            pendingIntroductions = attempts.filter { id, attempt in
                accounts.contains { $0.id == id && attempt.matches($0) }
            }
        }
        func admins(_ list: SyncJSON) -> Set<String> {
            var result = Set<String>()
            for server in list.mergeRows("servers") {
                for entry in server.mergeRows("accounts") where entry.mergeText("role") == "admin" {
                    guard let kid = SyncMerge.personID(entry) else { continue }
                    result.insert(server.mergeText("server_id") + "/" + entry.mergeText("account_id") + "/" + kid)
                }
            }
            return result
        }
        let credentials = next.mergeRows("openers").filter { $0.mergeText("type") == "passkey" }
        guard !credentials.isEmpty else { pendingPasskeyApprovals = nil; return }
        let previous = try list
        let current = admins(next)
        let added = current.subtracting(admins(previous))
        var outstanding = [String: Set<String>]()
        for credential in credentials {
            let id = credential.mergeText("id")
            var pending = (pendingPasskeyApprovals?[id] ?? []).intersection(current)
            if id == pendingAdminCredential {
                // The store accepted our registration. Even a lost response
                // and a later refresh must keep the Verify route available.
                pending = current
                pendingAdminCredential = nil
            } else if previous.mergeRows("openers").contains(where: { $0.mergeText("id") == id && $0.mergeText("type") == "passkey" }) {
                pending.formUnion(added)
            }
            if !pending.isEmpty { outstanding[id] = pending }
        }
        pendingPasskeyApprovals = outstanding.isEmpty ? nil : outstanding
    }
}

extension SyncStore {
    func rememberPendingAdminCredential(id: String, remote: SyncVault.Remote) throws {
        guard var state = vault, state.remote?.record == remote.record, state.remote?.token == remote.token else {
            throw SyncFailure.changed
        }
        guard accounts.contains(where: { $0.role == "admin" && $0.person != nil }) else { return }
        guard !registeredPasskeys.contains(where: { $0.id == id }) else { throw SyncPasskeyIssue.duplicate }
        state.pendingAdminCredential = id
        try save(state)
    }

    func clearPendingAdminCredential(id: String, remote: SyncVault.Remote) throws {
        guard var state = vault, state.pendingAdminCredential == id,
              state.remote?.record == remote.record, state.remote?.token == remote.token else { return }
        state.pendingAdminCredential = nil
        try save(state)
    }

    var hasUnboundAdminPasskeys: Bool { vault?.pendingPasskeyApprovals?.isEmpty == false }

    func needsPasskeyApproval(_ credential: String) -> Bool {
        vault?.pendingPasskeyApprovals?[credential]?.isEmpty == false
    }

    func beginPasskeyApproval(record: Data, credential: Data, secret: Data, started: ContinuousClock.Instant) throws {
        passkeyApproval = nil
        let deadline = started.advanced(by: .seconds(300))
        guard let vault, !Task.isCancelled, ContinuousClock.now < deadline else { return }
        passkeyApproval = try SyncPasskeyApproval(vault: vault, record: record, credential: credential,
                                                  secret: secret, deadline: deadline)
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if self?.passkeyApproval?.deadline == deadline { self?.passkeyApproval = nil }
        }
    }

    /// The opener has already been saved. A failed binding can be retried
    /// by verifying that passkey while signed in to the administrator account.
    @discardableResult
    func registerPasskeyApproval(record: Data, credential: Data, secret: Data) async throws -> Bool {
        guard let snapshot = vault, snapshot.remote?.record == record, snapshot.uncertainDelete == nil,
              snapshot.skippedOpeners?.contains("passkey/" + credential.syncEncoded) != true,
              try snapshot.list.syncObjects("openers").contains(where: {
                  $0["type"] as? String == "passkey" && $0["id"] as? String == credential.syncEncoded
              }) else { throw SyncFailure.changed }
        let members = try SyncAccount.all(snapshot.list.syncObjects("servers")).filter {
            $0.role == "admin" && $0.person != nil
        }
        var outstanding = Set(members.compactMap { member in member.personKeyID.map { member.id + "/" + $0 } })
        // If the app closes or a profile challenge is dismissed, Verify
        // remains available for every registration we could not confirm.
        func remember() throws {
            guard var state = vault, state.remote?.record == record else { throw SyncFailure.changed }
            var pending = state.pendingPasskeyApprovals ?? [:]
            pending[credential.syncEncoded] = outstanding.isEmpty ? nil : outstanding
            if pending != (state.pendingPasskeyApprovals ?? [:]) {
                state.pendingPasskeyApprovals = pending.isEmpty ? nil : pending
                try save(state)
            }
        }
        try remember()
        let revision = vaultRevision
        for member in members {
            try Task.checkCancellation()
            let binding = try SyncPasskeyApproval.Binding(member, credential: credential)
            let commitment = try SyncPasskeyApproval.Signer(binding: binding, record: record, secret: secret).key.commitment
            do {
                try await updateApprovals(member, writes: [binding.body(key: commitment)], registering: true, revision: revision)
                outstanding.remove(member.id + "/" + binding.personKeyID)
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        guard revision == vaultRevision else { throw SyncFailure.changed }
        try remember()
        return outstanding.isEmpty
    }

    func revokePasskeyApprovalsForDelete(_ snapshot: SyncVault) async throws {
        let openers = try snapshot.list.syncObjects("openers").map(SyncDeviceRemoval.openerID)
        try await revokePasskeyApprovals(in: snapshot, removing: Set(openers))
    }

    /// Complete all server revocations before changing the Sync record.
    /// Repeating a revocation after a lost reply is safe.
    func revokePasskeyApprovals(in snapshot: SyncVault, removing openers: Set<String>) async throws {
        let passkeys = openers.filter { $0.hasPrefix("passkey/") }
        guard !passkeys.isEmpty else { return }
        passkeyApproval = nil
        let revision = vaultRevision
        let members = try SyncAccount.all(snapshot.list.syncObjects("servers"))
        for member in members where member.person != nil && member.role != "user" {
            guard member.role == "admin" else { throw SyncFailure.identity }
            let writes = try passkeys.map { opener in
                let credential = try Data(syncEncoded: String(opener.dropFirst("passkey/".count)))
                let binding = try SyncPasskeyApproval.Binding(member, credential: credential)
                return binding.body(key: nil)
            }
            try await updateApprovals(member, writes: writes, registering: false, revision: revision)
            guard revision == vaultRevision else { throw SyncFailure.changed }
        }
    }

    private func updateApprovals(_ account: SyncAccount, writes: [SyncJSON], registering: Bool,
                                 revision: UInt64) async throws {
        try Task.checkCancellation()
        guard vaultRevision == revision, let state = vault, state.unverified?[account.id] != account.join,
              let epoch = state.sessionEpochs?[account.id], state.departures?[account.id] == nil
        else { throw SyncFailure.changed }
        let (server, session) = try await removalSession(account)
        guard server.proof == .validated || server.proof == .matched else { throw SyncFailure.identity }
        let capability = try await server.request("GET", "/api/v2/auth/keys/capability")
        guard capability["server_id"] as? String == account.server else { throw SyncFailure.identity }
        guard SyncPasskeyApproval.supported(capability) else { throw SyncFailure.unsupported }
        if registering { try SyncSignIn.requireCapability(capability, server: account.server, purpose: "enroll") }
        func write(_ headers: [String: String]) async throws {
            for body in writes {
                try Task.checkCancellation()
                guard vaultRevision == revision, try AccountStore.shared.accounts().contains(where: { row in
                    row.epoch == epoch && row.serverUserId == account.account && row.isSignedIn && row.tvOwner == nil &&
                        account.contains(row.origin) && row.accessToken.map { "Bearer " + $0 } == headers["Authorization"]
                }) else { throw SyncFailure.changed }
                try await server.request("PUT", "/api/v2/auth/keys/passkey-approval", headers: headers, body: body)
            }
        }
        if let headers = try await mainProfileHeaders(server: server, session: session, pin: "") {
            do { return try await write(headers) }
            catch SyncFailure.profilePINRequired {} // A profile token may have expired.
        }
        guard let prompt = SyncPasskeyPINPrompt.current else { throw SyncFailure.profilePINRequired }
        let pin = try await prompt.request(account)
        guard vaultRevision == revision else { throw SyncFailure.changed }
        guard let headers = try await mainProfileHeaders(server: server, session: session, pin: pin)
        else { throw SyncFailure.profilePINRequired }
        try await write(headers)
    }
}
#endif
