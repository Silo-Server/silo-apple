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
            state.restoration?[account.id] = .init(join: account.join, status: .connected)
        }
        if changed { try save(state) }
    }

    @discardableResult
    func introduce(_ account: SyncAccount) async throws -> SyncFailure? {
        guard vault?.restoration?[account.id]?.join == account.join else { throw SyncFailure.changed }
        let failure: SyncFailure?
        do {
            try await newSession(synced: account)
            failure = nil
        } catch is CancellationError { throw CancellationError() }
        catch { failure = error as? SyncFailure ?? .unavailable }
        guard var state = vault, state.restoration?[account.id]?.join == account.join,
              accounts.contains(where: { $0.id == account.id && $0.join == account.join })
        else { return .changed }
        let status = failure.map(SyncRestoreResult.status(for:)) ?? .connected
        state.restoration?[account.id] = SyncRestoreResult(join: account.join, status: status)
        try save(state)
        return failure
    }

    @discardableResult
    func introducePending() async throws -> [String: SyncFailure] {
        var failures = [String: SyncFailure]()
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
        guard canReceiveDevice, item.store == SyncServices.selected.store else { throw SyncFailure.identity }
        let transport = try SyncTransport(item.store)
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        let challenge = try options.syncString("challenge")
        let token = try Data.syncRandom()
        let hash = token.syncHash.syncEncoded
        let body: SyncJSON = ["challenge": challenge, "proof": try item.proof(challenge: challenge, tokenHash: hash),
                              "device": ["token_hash": hash]]
        let record = try await transport.request("POST", "/v1/open", body: body)
        try await attach(transport, record: record, id: item.record, device: token, secret: item.secret,
                         type: "app-key", credential: item.keyID)
    }
}

/// Only the opener travels in an encrypted device backup. Device keys, sessions
/// and the installation's local vault key remain on the original installation.
enum SyncPlatformTransfer {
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
            get throws { try SyncCrypto.appKey(secret).publicKey.x963Representation.syncHash.prefix(16).syncEncoded }
        }

        func proof(challenge: String, tokenHash: String) throws -> SyncJSON {
            let bytes = Data("silo-sync-v1.open.\(challenge).\(record.syncEncoded).\(tokenHash)".utf8)
            let sig = try SyncCrypto.appKey(secret).signature(for: bytes)
            return try ["type": "app-key", "record_id": record.syncEncoded, "kid": keyID, "sig": sig.rawRepresentation.syncEncoded]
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
        guard status == errSecSuccess else { throw SyncFailure.storage }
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
