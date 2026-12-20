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

    static func requiresBinding(_ capability: SyncJSON, previouslySupported: Bool) throws -> Bool {
        guard capability["protocol"] as? String == "silo-sync-v2",
              (capability["signature_suites"] as? [String])?.contains("ML-DSA-44-SHA256-KID") == true,
              (capability["sealed_reply_suites"] as? [String])?.contains("MLKEM768-HKDF-SHA256-AES256GCM") == true,
              let state = capability["state"] as? String, ["available", "disabled", "not_configured"].contains(state)
        else { throw SyncFailure.unsupported }
        if supported(capability) { return true }
        // Skip a legacy server only when a prior binding can be ruled out.
        guard !previouslySupported else { throw SyncFailure.unsupported }
        return false
    }

    // Never put these signers into SyncVault. Limit them to the memberships
    // present when this credential opened the list on this installation.
    let deadline: ContinuousClock.Instant
    private let device: String
    private let record: Data
    private let tokenHash: Data
    private let credentialID: String
    private let grants: [String: (join: String, signer: Signer)]

    init(vault: SyncVault, record: Data, credential: Data, secret: Data, deadline: ContinuousClock.Instant,
         only accountID: String? = nil) throws {
        guard let remote = vault.remote, remote.record == record else { throw SyncFailure.changed }
        self.deadline = deadline
        self.record = record
        device = vault.id
        tokenHash = remote.token.syncHash
        credentialID = credential.syncEncoded
        var entries = [String: (String, Signer)]()
        for member in try SyncAccount.all(vault.list.syncObjects("servers"))
            where (accountID == nil || member.id == accountID) && member.role == "admin" &&
                member.person != nil && vault.restoration?[member.id]?.join == member.join {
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

/// Local work for one removed credential. A retry never borrows the key,
/// account, or session of a later membership with the same account number.
struct SyncPasskeyRetirement: Codable, Hashable {
    let accountID: String
    let join: String
    let personKeyID: String
    let tag: String

    init(_ member: SyncAccount, credential: Data) throws {
        let binding = try SyncPasskeyApproval.Binding(member, credential: credential)
        accountID = member.id
        join = member.join
        personKeyID = binding.personKeyID
        tag = binding.tag
    }

    func matches(_ member: SyncAccount) -> Bool {
        member.id == accountID && member.join == join && member.personKeyID == personKeyID
    }
}

extension SyncVault {
    // A different device could have registered a binding without this
    // installation ever seeing the server advertise the optional suite.
    func mayHaveApproval(_ member: SyncAccount, in snapshot: SyncJSON) -> Bool {
        guard let key = member.personKeyID else { return true }
        if approvalServers?.contains(member.id + "/" + key) == true { return true }
        let devices = snapshot.mergeRows("devices")
        guard devices.contains(where: { $0.mergeText("id") == id }) else { return true }
        return (devices + snapshot.mergeMap("removed").mergeRows("devices")).contains {
            $0.mergeText("kind") != "tv" && $0.mergeText("id") != id
        }
    }

    // The same path sees a successful rekey, a later read after a lost
    // response, and an authenticated removal made on another device.
    private mutating func trackPasskeyRetirements(_ next: SyncJSON) throws {
        let removed = Set(next.mergeMap("removed").mergeRows("openers").map { $0.mergeText("id") })
        let prior = try list
        let seen = Set(prior.mergeMap("removed").mergeRows("openers").map { $0.mergeText("id") })
        let retired = removed.subtracting(seen).compactMap { entry -> Data? in
            guard entry.hasPrefix("passkey/"),
                  let credential = try? Data(syncEncoded: String(entry.dropFirst("passkey/".count))),
                  (1...1023).contains(credential.count) else { return nil }
            return credential
        }
        guard !retired.isEmpty || passkeyRetirements != nil || approvalServers != nil else { return }
        let members = try SyncAccount.all(next.syncObjects("servers")).filter { $0.person != nil }
        // captureDepartures has already detached the old membership. Move
        // only its scoped public tags to its own cleanup job before pruning.
        if let departures, !departures.isEmpty {
            for member in try SyncAccount.all(prior.syncObjects("servers")) where member.person != nil {
                guard let job = departures.values.first(where: {
                    $0.epoch != nil && $0.logoutDone != true && $0.account.id == member.id &&
                        $0.account.join == member.join && $0.account.personKeyID == member.personKeyID
                }) else { continue }
                var tags = Set((passkeyRetirements ?? []).filter { $0.matches(member) }.map(\.tag))
                if member.role != "user" {
                    for credential in retired {
                        tags.insert(try SyncPasskeyRetirement(member, credential: credential).tag)
                    }
                }
                if !tags.isEmpty {
                    let confirm = mayHaveApproval(member, in: next)
                    self.departures?[job.id]?.approvalTags = tags.union(job.approvalTags ?? [])
                    self.departures?[job.id]?.confirmApprovals = confirm || job.confirmApprovals == true
                }
            }
        }
        approvalServers = approvalServers?.intersection(members.compactMap { member in
            member.personKeyID.map { member.id + "/" + $0 }
        })
        var work = (passkeyRetirements ?? []).filter { task in members.contains(where: task.matches) }
        for member in members where member.role != "user" {
            for credential in retired {
                work.insert(try SyncPasskeyRetirement(member, credential: credential))
            }
        }
        passkeyRetirements = work.isEmpty ? nil : work
    }

    // Remember which admin memberships still need a real passkey verification
    // on this installation. Never upload this state or retain the PRF for later.
    mutating func reconcilePasskeyApprovals(in next: SyncJSON, remote: Remote?) throws {
        guard let remote, remote.record == self.remote?.record, remote.store == self.remote?.store else {
            pendingPasskeyApprovals = nil
            passkeyRetirements = nil
            approvalServers = nil
            pendingAdminCredential = nil
            pendingIntroductions = nil
            return
        }
        try trackPasskeyRetirements(next)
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
            // An empty set records a finished verification. A missing entry
            // belongs to a credential never checked on this installation.
            if !current.isEmpty && (!pending.isEmpty || pendingPasskeyApprovals?[id] != nil) {
                outstanding[id] = pending
            }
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

    var hasUnboundAdminPasskeys: Bool { vault?.pendingPasskeyApprovals?.values.contains { !$0.isEmpty } == true }

    func needsPasskeyApproval(_ credential: String) -> Bool {
        vault?.pendingPasskeyApprovals?[credential]?.isEmpty == false
    }

    func beginPasskeyApproval(record: Data, credential: Data, secret: Data, started: ContinuousClock.Instant,
                              only accountID: String? = nil) throws {
        passkeyApproval = nil
        let deadline = started.advanced(by: .seconds(300))
        guard let vault, !Task.isCancelled, ContinuousClock.now < deadline else { return }
        passkeyApproval = try SyncPasskeyApproval(vault: vault, record: record, credential: credential,
                                                  secret: secret, deadline: deadline, only: accountID)
        Task { @MainActor [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if self?.passkeyApproval?.deadline == deadline { self?.passkeyApproval = nil }
        }
    }

    func canRetryWithPasskey(_ member: SyncAccount) -> Bool {
        guard let state = vault, state.remote != nil, state.uncertainDelete == nil,
              member.role == "admin", member.person != nil, state.sessionEpochs?[member.id] == nil,
              state.departures?[member.id] == nil, !state.registeredPasskeys.isEmpty,
              let status = restoreStatus(for: member), status.canRetry,
              status != .pending || activeRestore == nil else { return false }
        return accounts.contains { $0.id == member.id && $0.join == member.join && $0.role == "admin" &&
            $0.personKeyID == member.personKeyID }
    }

    /// A retry opens the current device's authenticated copy. Posting to /open
    /// again would enroll another device. Verification here cannot bind a key.
    @discardableResult
    func retryWithPasskey(_ member: SyncAccount, securityKey: Bool,
                          authenticate: @MainActor (String, Bool) async throws -> SyncPasskeys.Assertion = { base, key in
        let options = try await SyncTransport(base).request("POST", "/v1/open/options", body: [:])
        return try await SyncPasskeys(options, base: base, securityKey: key).assert()
    }) async throws -> SyncFailure? {
        guard canRetryWithPasskey(member), let remote = vault?.remote else { throw SyncFailure.changed }
        let retry = UUID()
        passkeyRetry = retry
        passkeyApproval = nil
        defer {
            if passkeyRetry == retry { passkeyRetry = nil; passkeyApproval = nil }
        }
        let revision = vaultRevision
        let credential = try await authenticate(remote.store, securityKey)
        let started = ContinuousClock.now
        try Task.checkCancellation()
        guard passkeyRetry == retry, vaultRevision == revision, credential.userID == remote.record,
              let entry = registeredPasskeys.first(where: { $0.id == credential.credentialID.syncEncoded })
        else { throw SyncFailure.changed }
        let response = try await recordRequest(remote, "GET", remote.headers, nil)
        try Task.checkCancellation()
        guard passkeyRetry == retry, vaultRevision == revision, canRetryWithPasskey(member) else { throw SyncFailure.changed }
        do {
            try verifyPasskeyCopy(entry, remote: remote, response: response, secret: credential.secret)
        } catch SyncFailure.changed {
            try await refresh(force: true, settle: false)
            throw SyncFailure.changed
        }
        try beginPasskeyApproval(record: remote.record, credential: credential.credentialID,
                                 secret: credential.secret, started: started, only: member.id)
        guard let state = vault, try passkeyApproval?.signer(for: member, in: state) != nil else { throw SyncFailure.changed }
        return try await introduce(member)
    }

    /// Called only after a server identity and its advertised suites have
    /// been verified over authenticated TLS. Retain this even if a PIN
    /// prompt is later dismissed or a registration reply is lost.
    func rememberApprovalSupport(_ account: SyncAccount, in snapshot: SyncVault) throws {
        guard let kid = account.personKeyID else { return }
        let scope = account.id + "/" + kid
        guard snapshot.approvalServers?.contains(scope) != true else { return }
        var current = snapshot
        current.approvalServers = (current.approvalServers ?? []).union([scope])
        try save(current)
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
        guard !members.isEmpty else { return true }
        let scopes = Set(members.compactMap { member in member.personKeyID.map { member.id + "/" + $0 } })
        var outstanding = snapshot.pendingPasskeyApprovals?[credential.syncEncoded]?.intersection(scopes) ?? scopes
        // If the app closes or a profile challenge is dismissed, Verify
        // remains available for every registration we could not confirm.
        func remember() throws {
            guard var state = vault, state.remote?.record == record else { throw SyncFailure.changed }
            var pending = state.pendingPasskeyApprovals ?? [:]
            pending[credential.syncEncoded] = outstanding
            if pending != (state.pendingPasskeyApprovals ?? [:]) {
                state.pendingPasskeyApprovals = pending
                try save(state)
            }
        }
        try remember()
        var revision = vaultRevision
        for member in members {
            try Task.checkCancellation()
            let binding = try SyncPasskeyApproval.Binding(member, credential: credential)
            let scope = member.id + "/" + binding.personKeyID
            guard outstanding.contains(scope) else { continue }
            let commitment = try SyncPasskeyApproval.Signer(binding: binding, record: record, secret: secret).key.commitment
            do {
                try await updateApprovals(member, writes: [binding.body(key: commitment)], registering: true, revision: &revision)
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
            guard revision == vaultRevision else { throw SyncFailure.changed }
            outstanding.remove(scope)
            try remember()
            revision = vaultRevision
        }
        guard revision == vaultRevision else { throw SyncFailure.changed }
        return outstanding.isEmpty
    }

    func revokePasskeyApprovalsForDelete(_ snapshot: SyncVault, revision: inout UInt64) async throws {
        let passkeys = try snapshot.list.syncObjects("openers").filter { $0.mergeText("type") == "passkey" }
        guard !passkeys.isEmpty else { return }
        passkeyApproval = nil
        let members = try SyncAccount.all(snapshot.list.syncObjects("servers"))
        for member in members where member.person != nil && member.role != "user" {
            let writes = try passkeys.map { opener in
                let binding = try SyncPasskeyApproval.Binding(member, credential: opener.syncBytes("id"))
                return binding.body(key: nil)
            }
            // Journal the repair before the first remote write, including
            // partial batches and lost replies. A successful delete clears it.
            guard revision == vaultRevision, var current = vault, let kid = member.personKeyID else {
                throw SyncFailure.changed
            }
            var pending = current.pendingPasskeyApprovals ?? [:]
            for opener in passkeys {
                pending[try opener.syncString("id"), default: []].insert(member.id + "/" + kid)
            }
            if pending != current.pendingPasskeyApprovals {
                current.pendingPasskeyApprovals = pending
                try save(current)
                revision = vaultRevision
            }
            try await updateApprovals(member, writes: writes, registering: false, revision: &revision)
            guard revision == vaultRevision else { throw SyncFailure.changed }
        }
    }

    var pendingPasskeyRemovals: [SyncAccount] {
        guard let work = vault?.passkeyRetirements, !work.isEmpty else { return [] }
        return accounts.filter { member in work.contains { $0.matches(member) } }
    }

    func settlePasskeyRetirements(
        send: (@MainActor (SyncAccount, [SyncJSON]) async throws -> Void)? = nil
    ) async throws {
        guard let remote = vault?.remote else { return }
        for member in pendingPasskeyRemovals {
            try Task.checkCancellation()
            guard let state = vault, state.uncertainDelete == nil, let work = state.passkeyRetirements,
                  state.remote?.record == remote.record, state.remote?.token == remote.token,
                  state.remote?.store == remote.store else { return }
            var revision = vaultRevision
            let due = work.filter { $0.matches(member) }
            guard !due.isEmpty else { continue }
            let writes: [SyncJSON] = due.map { ["person_key_id": $0.personKeyID, "tag": $0.tag] }
            do {
                if let send { try await send(member, writes) }
                else { try await updateApprovals(member, writes: writes, registering: false, revision: &revision) }
            } catch is CancellationError {
                // A dismissed PIN prompt leaves the accepted store removal
                // and every unfinished retirement available in Settings.
                try Task.checkCancellation()
                return
            } catch { continue }
            // Keep concurrent edits and acknowledge only the exact work sent.
            guard var current = vault, current.id == state.id, current.uncertainDelete == nil,
                  current.remote?.record == remote.record, current.remote?.store == remote.store,
                  current.remote?.token == remote.token, let latest = current.passkeyRetirements else { return }
            let remaining = latest.subtracting(due)
            if remaining == latest { continue }
            current.passkeyRetirements = remaining.isEmpty ? nil : remaining
            try save(current)
        }
    }

    private func updateApprovals(_ account: SyncAccount, writes: [SyncJSON], registering: Bool,
                                 revision: inout UInt64) async throws {
        try Task.checkCancellation()
        guard vaultRevision == revision, let state = vault, state.unverified?[account.id] != account.join,
              let kid = account.personKeyID, state.departures?[account.id] == nil
        else { throw SyncFailure.changed }
        let known = state.approvalServers?.contains(account.id + "/" + kid) == true
        let confirm = registering ? known : state.mayHaveApproval(account, in: try state.list)
        func checkCapability(_ server: SyncTransport) async throws -> Bool {
            guard server.proof == .validated || server.proof == .matched else { throw SyncFailure.identity }
            let capability = try await server.request("GET", "/api/v2/auth/keys/capability")
            guard capability["server_id"] as? String == account.server else { throw SyncFailure.identity }
            guard try SyncPasskeyApproval.requiresBinding(capability, previouslySupported: confirm) else { return false }
            if !known {
                guard revision == vaultRevision, let current = vault else { throw SyncFailure.changed }
                try rememberApprovalSupport(account, in: current)
                revision = vaultRevision
            }
            if registering { try SyncSignIn.requireCapability(capability, server: account.server, purpose: "enroll") }
            return true
        }
        guard let epoch = state.sessionEpochs?[account.id] else {
            // Check whether this is a legacy server before asking for a session.
            if !known {
                let server = try await account.connect(key: true)
                guard try await checkCapability(server) else { return }
            }
            throw SyncFailure.changed
        }
        let (server, session, role) = try await checkedRemovalSession(account)
        guard server.proof == .validated || server.proof == .matched else { throw SyncFailure.identity }
        // Promotion revokes the old person key, so a demoted login can
        // never use this binding again. Only trust the live account reply.
        if role == "user" { return }
        guard try await checkCapability(server) else { return }
        let expected = revision
        try await writeApprovals(account, server: server, session: session, writes: writes) {
            guard self.vaultRevision == expected, try AccountStore.shared.accounts().contains(where: { row in
                row.epoch == epoch && row.serverUserId == account.account && row.isSignedIn && row.tvOwner == nil &&
                    account.contains(row.origin) && row.accessToken.map { "Bearer " + $0 } == session["Authorization"]
            }) else { throw SyncFailure.changed }
        }
    }

    func writeApprovals(_ account: SyncAccount, server: SyncTransport, session: [String: String],
                        writes: [SyncJSON], validate: () throws -> Void) async throws {
        func write(_ headers: [String: String]) async throws {
            for body in writes {
                try Task.checkCancellation()
                try validate()
                try await server.request("PUT", "/api/v2/auth/keys/passkey-approval", headers: headers, body: body)
            }
        }
        try validate()
        if let headers = try await mainProfileHeaders(server: server, session: session, pin: "") {
            do { return try await write(headers) }
            catch SyncFailure.profilePINRequired {} // A profile token may have expired.
        }
        guard let prompt = SyncPasskeyPINPrompt.current else { throw SyncFailure.profilePINRequired }
        let pin = try await prompt.request(account)
        try validate()
        guard let headers = try await mainProfileHeaders(server: server, session: session, pin: pin)
        else { throw SyncFailure.profilePINRequired }
        try await write(headers)
    }
}
#endif
