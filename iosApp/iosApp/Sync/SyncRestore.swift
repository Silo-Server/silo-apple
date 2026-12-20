#if !os(tvOS)
import CryptoKit
import Foundation
import Security

struct SyncRestoreResult: Codable, Equatable {
    enum Status: String, Codable {
        case pending, connected, approval, offline, provider, manual, denied
    }

    let join: String
    let status: Status
    struct SignIn: Codable, Equatable {
        let origin: String
        let previous: Set<UUID>
    }
    var signIn: SignIn?

    static func status(for error: Error) -> Status {
        switch error as? SyncFailure {
        case .approvalRequired: .approval
        case .approvalDenied, .providerDenied: .denied
        case .providerRenewal: .provider
        case .renewSignIn, .unsupported, .identity, .signatureInvalid, .server(401), .server(403): .manual
        default: .offline
        }
    }
}

struct SyncPendingRecovery: Codable, Equatable {
    let previous: String?
    let id: String?
    let record: Data
    let version: Int
}

extension SyncVault {
    /// Save the work with the new list so cancellation or a restart cannot lose an account.
    mutating func queueIntroductions() throws {
        let accounts = try SyncAccount.all(list.syncObjects("servers"))
        var results = [String: SyncRestoreResult]()
        for account in accounts where sessionEpochs?[account.id] == nil {
            let manual = account.person == nil || unverified?[account.id] == account.join
            let status: SyncRestoreResult.Status = manual ? .manual : .pending
            results[account.id] = .init(join: account.join, status: status)
        }
        restoration = results.isEmpty ? nil : results
    }
}

extension SyncStore {
    var restoringAccounts: [SyncAccount] {
        accounts.filter { account in vault?.restoration?[account.id]?.join == account.join }
    }

    /// Only a new verified session for the requested membership can finish
    /// a manual restoration. An older session can still be cached after a
    /// provider asks the user to renew it.
    func beginRestoreSignIn(_ account: SyncAccount, address: String, saved: [Account]) throws {
        guard var state = vault, var result = state.restoration?[account.id], result.join == account.join,
              result.status != .connected else { return }
        guard account.contains(address),
              restoringAccounts.contains(where: { $0.id == account.id && $0.join == account.join })
        else { throw SyncFailure.changed }
        let previous = saved.filter { $0.serverUserId == account.account && account.contains($0.origin) }
        result.signIn = .init(origin: address, previous: Set(previous.compactMap(\.epoch)))
        state.restoration?[account.id] = result
        try save(state)
    }

    func reconcileRestoreSignIns(_ saved: [Account], verifiedServer: (Account) -> String?) throws {
        guard var state = vault else { return }
        var changed = false
        for account in restoringAccounts {
            guard var result = state.restoration?[account.id], let request = result.signIn else { continue }
            // Reopening Sync finishes this attempt, even if sign-in was
            // cancelled or the user chose a different server account.
            changed = true
            result.signIn = nil
            state.restoration?[account.id] = result
            guard account.contains(request.origin), state.unverified?[account.id] != account.join,
                  let session = saved.first(where: { row in
                      row.isSignedIn && row.serverUserId == account.account && row.tvOwner == nil &&
                          row.origin == request.origin && verifiedServer(row) == account.server
                  }), let epoch = session.epoch, !request.previous.contains(epoch) else { continue }
            if state.sessionEpochs == nil { state.sessionEpochs = [:] }
            state.sessionEpochs?[account.id] = epoch
            state.clearPendingApprovalKey(account.id)
            state.restoration?[account.id] = .init(join: account.join, status: .connected)
        }
        if changed { try save(state) }
    }

    private var hasRetryableRestoration: Bool {
        restoringAccounts.contains { account in
            let status = vault?.restoration?[account.id]?.status
            return status == .pending || status == .approval || status == .offline
        }
    }

    @discardableResult
    func introduce(_ account: SyncAccount) async throws -> SyncFailure? {
        guard vault?.restoration?[account.id]?.join == account.join else { throw SyncFailure.changed }
        let failure: SyncFailure?
        do {
            try await newSession(synced: account)
            failure = nil
        } catch is CancellationError {
            discardApprovalSecret()
            throw CancellationError()
        }
        catch { failure = error as? SyncFailure ?? .unavailable }
        guard var state = vault, state.restoration?[account.id]?.join == account.join,
              accounts.contains(where: { $0.id == account.id && $0.join == account.join })
        else { return .changed }
        let status = failure.map(SyncRestoreResult.status(for:)) ?? .connected
        if status == .offline, state.pendingApprovalKeys?[account.id] == nil,
           state.restoration?[account.id]?.status == .approval,
           state.sessionEpochs?[account.id] == nil, let key = state.keys[account.id] {
            try? state.recordPendingApprovalKey(key, for: account)
        } else if status == .connected || status == .denied {
            state.clearPendingApprovalKey(account.id)
        }
        state.restoration?[account.id] = SyncRestoreResult(join: account.join, status: status)
        try save(state)
        if !hasRetryableRestoration { discardApprovalSecret() }
        return failure
    }

    @discardableResult
    func introducePending() async throws -> [String: SyncFailure] {
        var failures = [String: SyncFailure]()
        // The restore's PRF output is needed only while accounts wait for it,
        // and never past a cancellation.
        defer {
            if Task.isCancelled || !hasRetryableRestoration {
                discardApprovalSecret()
            }
        }
        for account in restoringAccounts {
            try Task.checkCancellation()
            switch vault?.restoration?[account.id]?.status {
            case .pending:
                failures[account.id] = try await introduce(account)
            case .manual:
                failures[account.id] = .renewSignIn
            default: break
            }
        }
        return failures
    }

    func openTransferred(_ item: SyncPlatformTransfer.Item) async throws {
        if try await resolvePendingAttach() {
            try await finishAppKeyRotation()
            return
        }
        guard canReceiveDevice, item.store == SyncServices.selected.store else { throw SyncFailure.identity }
        let transport = try SyncTransport(item.store)
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        let challenge = try options.syncString("challenge")
        let token = try Data.syncRandom()
        let hash = token.syncHash.syncEncoded
        let body: SyncJSON = ["challenge": challenge, "proof": try item.proof(challenge: challenge, tokenHash: hash),
                              "device": ["token_hash": hash]]
        let record = try await transport.request("POST", "/v1/open", body: body)
        // The platform transfer left the same secret on two phones. This one
        // makes its own secret and opener and drops the transferred opener in
        // a rekey (list.md, "App-held key"). The plan is saved with the
        // registration, so it starts with the adoption, after a restart too,
        // and resumes on the next reconcile without opening this device again.
        let plan = SyncAppKeyRotation(record: item.record, store: try SyncTransport(item.store).base,
                                      retired: try item.keyID, secret: try .syncRandom())
        try await attach(transport, record: record, id: item.record, device: token, secret: item.secret,
                         type: "app-key", credential: item.keyID, transfer: plan)
        guard let remote = vault?.remote, remote.record == item.record, remote.appSecret == item.secret,
              vault?.appKeyRotation == plan else { throw SyncFailure.changed }
        try await finishAppKeyRotation()
    }

    /// Completes a pending transfer rotation. The transferred secret stays in
    /// use, locally and in the transfer item, until the store's list shows
    /// this device's new opener and no longer shows the transferred one.
    /// `challenge` and `post` default to the store; tests inject them.
    func finishAppKeyRotation(
        challenge: (@MainActor (SyncVault.Remote) async throws -> String)? = nil,
        post: (@MainActor (SyncVault.Remote, SyncJSON) async throws -> SyncJSON)? = nil,
        writeTransfer: ((SyncVault.Remote) throws -> Void)? = nil
    ) async throws {
        guard let pending = vault?.appKeyRotation else { return }
        guard let remote = vault?.remote, remote.record == pending.record, remote.store == pending.store else {
            // Sync was turned off or moved to another record: nothing of this
            // record remains here to rotate.
            guard var state = vault, state.appKeyRotation == pending else { throw SyncFailure.changed }
            state.appKeyRotation = nil
            try save(state)
            return
        }
        let key = try SyncCrypto.appKey(pending.secret)
        let retired = "app-key/" + pending.retired
        // Decide from the store's current copy: an earlier attempt whose
        // answer was lost may already have landed.
        try await refresh(force: true, settle: false)
        guard let state = vault, state.appKeyRotation == pending, state.remote?.record == pending.record else {
            throw SyncFailure.changed
        }
        let (added, stale) = try pending.status(in: state.list, own: state.id, kid: key.kid)
        if added && !stale { return try confirmAppKeyRotation(pending, writeTransfer: writeTransfer) }
        var adding: ((SyncVault.Remote, Data) throws -> (SyncJSON, SyncJSON))?
        if !added {
            let opener: @MainActor (SyncVault.Remote) async throws -> String = challenge ?? { remote in
                try await SyncTransport(remote.store).request("POST", "/v1/open/options", body: [:]).syncString("challenge")
            }
            let proofChallenge = try await opener(remote)
            let input = "\(SyncCrypto.protocolName).opener.\(proofChallenge).\(pending.record.syncEncoded)"
            let proof: SyncJSON = ["challenge": proofChallenge, "public_key": key.commitment.syncEncoded,
                                   "sig": try key.sign(Data(input.utf8)).syncEncoded]
            let own = state.id
            // The new opener rides in the same rekey that drops the transferred
            // one: the new epoch's list key is never wrapped to the transferred opener.
            adding = { rotated, wrapSecret in
                try rotated.makeOpener(type: "app-key", id: key.kid, secret: pending.secret, wrapSecret: wrapSecret,
                                       proof: proof, device: own)
            }
        }
        try await performRekey(removing: nil, opener: stale ? retired : nil, adding: adding, post: post ?? { remote, body in
            try await SyncTransport(remote.store).request("POST", remote.path + "/rekey", headers: remote.headerForWrite, body: body)
        })
        guard let current = vault, current.appKeyRotation == pending else { throw SyncFailure.changed }
        let (landed, remains) = try pending.status(in: current.list, own: current.id, kid: key.kid)
        guard landed && !remains else { throw SyncFailure.changed }
        try confirmAppKeyRotation(pending, writeTransfer: writeTransfer)
    }

    private func confirmAppKeyRotation(_ pending: SyncAppKeyRotation,
                                       writeTransfer: ((SyncVault.Remote) throws -> Void)?) throws {
        guard var state = vault, state.appKeyRotation == pending, var remote = state.remote,
              remote.record == pending.record, remote.store == pending.store else { throw SyncFailure.changed }
        remote.appSecret = pending.secret
        state.remote = remote
        state.appKeyRotation = nil
        guard SyncPlatformTransfer.status(in: state, saved: nil) == .needsWrite else { throw SyncFailure.changed }
        // The persisted plan survives either write failing. Repeating the same
        // Keychain update after a crash does not create another opener.
        if let writeTransfer { try writeTransfer(remote) }
        else if usesKeychain { try SyncPlatformTransfer.store(remote) }
        try save(state)
    }

    func retryTransfer(for expected: SyncVault.Remote) async throws {
        // Authentication can suspend between the tap and this call.
        guard usesKeychain, let state = vault, let remote = state.remote, remote == expected else {
            throw SyncFailure.changed
        }
        if state.appKeyRotation != nil {
            try await finishAppKeyRotation()
        } else {
            guard SyncPlatformTransfer.status(in: state, saved: nil) == .needsWrite else { throw SyncFailure.changed }
            try SyncPlatformTransfer.store(remote)
        }
    }
}

/// A transfer rotation in progress: the record it belongs to, the key ID of
/// the transferred app-held key it retires, and the replacement secret.
/// Stored only in the encrypted vault.
struct SyncAppKeyRotation: Codable, Equatable {
    let record: Data
    let store: String
    let retired: String
    let secret: Data

    /// Whether this device's new opener is in the list, and whether the
    /// transferred opener still is.
    func status(in list: SyncJSON, own: String, kid: String) throws -> (added: Bool, stale: Bool) {
        let openers = try list.syncObjects("openers")
        let added = openers.contains {
            $0["type"] as? String == "app-key" && $0["id"] as? String == kid && $0["device"] as? String == own
        }
        let stale = openers.contains { $0["type"] as? String == "app-key" && $0["id"] as? String == retired }
        return (added, stale)
    }
}

/// Only the opener travels in an encrypted device backup. Device keys, sessions
/// and the installation's local vault key remain on the original installation.
enum SyncPlatformTransfer {
    enum Status { case none, ready, rotating, needsWrite, unavailable }

    static func status(in state: SyncVault, saved: Item?) -> Status {
        guard let remote = state.remote, remote.appSecret != nil else { return .none }
        if state.appKeyRotation != nil { return .rotating }
        // The source device can still have the same secret in both places
        // after the receiving device has retired its opener.
        guard let expected = try? Item(remote), let kid = try? expected.keyID,
              let list = try? state.list,
              state.skippedOpeners?.contains("app-key/" + kid) != true,
              !list.mergeMap("removed").mergeRows("openers").contains(where: { $0.mergeText("id") == "app-key/" + kid }),
              list.mergeRows("openers").contains(where: {
                  $0.mergeText("type") == "app-key" && $0.mergeText("id") == kid && $0.mergeText("device") == state.id
              }) else { return .unavailable }
        return saved == expected ? .ready : .needsWrite
    }

    struct Item: Equatable {
        let record: Data
        let secret: Data
        let store: String

        init(_ text: String) throws {
            let parts = text.components(separatedBy: ".")
            guard [3, 4].contains(parts.count), parts[0] == "silo-app-key-v1" else { throw SyncFailure.malformed }
            record = try Data(syncEncoded: parts[1], length: 16)
            secret = try Data(syncEncoded: parts[2], length: 32)
            if parts.count == 4 {
                guard let address = String(data: try Data(syncEncoded: parts[3]), encoding: .utf8) else { throw SyncFailure.malformed }
                store = try SyncTransport(address).base
            } else { store = SyncPlatform.hosted }
        }

        init(_ remote: SyncVault.Remote) throws {
            guard let secret = remote.appSecret, secret.count == 32, remote.record.count == 16 else { throw SyncFailure.malformed }
            self.secret = secret
            record = remote.record
            store = try SyncTransport(remote.store).base
        }

        var text: String {
            let suffix = store == SyncPlatform.hosted ? "" : "." + Data(store.utf8).syncEncoded
            return "silo-app-key-v1." + record.syncEncoded + "." + secret.syncEncoded + suffix
        }

        var keyID: String {
            get throws { try SyncCrypto.appKey(secret).kid }
        }

        /// `silo-sync-v2.open.<challenge>.<record ID>.<device token_hash>`, signed by the app-held key.
        func proof(challenge: String, tokenHash: String) throws -> SyncJSON {
            let key = try SyncCrypto.appKey(secret)
            let bytes = Data("\(SyncCrypto.protocolName).open.\(challenge).\(record.syncEncoded).\(tokenHash)".utf8)
            return try ["type": "app-key", "record_id": record.syncEncoded, "kid": key.kid, "sig": key.sign(bytes).syncEncoded]
        }
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.siloserver.sync.transfer",
         kSecAttrAccount as String: "silo-app-key-v1",
         kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }

    static func store(_ remote: SyncVault.Remote) throws {
        let item = try Item(remote)
        let attributes: [String: Any] = [kSecValueData as String: Data(item.text.utf8),
                                        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess, try read() == item else { throw SyncFailure.storage }
    }

    /// On the welcome screen only check for the item. Read the opener
    /// after the person chooses to continue and unlocks the device.
    static var available: Bool {
        var params = query
        params[kSecReturnAttributes as String] = true
        var attributes: CFTypeRef?
        return SecItemCopyMatching(params as CFDictionary, &attributes) == errSecSuccess
    }

    static func read() throws -> Item? {
        var params = query
        params[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(params as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data,
              let text = String(data: data, encoding: .utf8) else { throw SyncFailure.storage }
        return try Item(text)
    }

    static func forget(_ remote: SyncVault.Remote) {
        guard let saved = try? read(), saved.record == remote.record, saved.store == remote.store else { return }
        SecItemDelete(query as CFDictionary)
    }
}
#endif
