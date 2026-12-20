#if !os(tvOS)
import CryptoKit
import Foundation
import Observation
import Security

struct SyncRestoreResult: Codable, Equatable {
    enum Status: String, Codable {
        case pending, connected, approval, offline, provider, manual, denied, pin, review, address

        var canRetry: Bool { self == .pending || self == .offline || self == .approval }
        var canSignInDirectly: Bool { self != .connected && self != .pending && self != .denied }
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
        case .primaryRequired, .profilePINRequired: .pin
        case .identity, .signatureInvalid, .serverKeyChanged, .personKeyConflict, .changed: .review
        case .renewSignIn, .unsupported, .sessionCannotManageKeys, .server(401), .server(403): .manual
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

/// The choice belongs to this restore attempt. Ordinary saved server logins
/// are never added to the incoming Sync list. An offline Sync list has its
/// own profiles and removal history and requires explicit consent to merge.
struct SyncImportReview: Equatable {
    let incoming: [SyncAccountLabel]
    let local: [SyncAccountLabel]
    let sessions: [SyncLoginSelection]
    let combinesLists: Bool

    init?(members: [SyncAccount], offline: [SyncAccount], hasLocalData: Bool,
          saved: [Account], verifiedServer: (Account) -> String?) {
        let affected = saved.filter { login in
            members.contains { $0.server == verifiedServer(login) || $0.contains(login.origin) }
        }
        guard hasLocalData || !affected.isEmpty else { return nil }
        combinesLists = hasLocalData
        incoming = members.map(SyncAccountLabel.init(member:))
        sessions = affected.map(SyncLoginSelection.init)
        local = offline.map(SyncAccountLabel.init(member:)) + affected.filter { login in
            !offline.contains { $0.account == login.serverUserId && $0.contains(login.origin) }
        }.map(SyncAccountLabel.init(login:))
    }
}

/// Scope the presenter to the operation that opened the list. The receiver
/// sheet and the passkey sheet never take ownership of one another's choices.
@MainActor @Observable
final class SyncImportPrompt {
    @TaskLocal static var current: SyncImportPrompt?
    private(set) var review: SyncImportReview?
    private var continuation: CheckedContinuation<Bool, Never>?

    func confirm(_ choice: SyncImportReview) async throws {
        try Task.checkCancellation()
        guard continuation == nil else { throw SyncFailure.changed }
        let accepted = await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                continuation = answer
                review = choice
            }
        } onCancel: {
            Task { @MainActor in self.resolve(false) }
        }
        guard accepted, !Task.isCancelled else { throw CancellationError() }
    }

    func resolve(_ accepted: Bool) {
        let answer = continuation
        continuation = nil
        review = nil
        answer?.resume(returning: accepted)
    }
}

extension SyncVault {
    /// Save the work with the new list so cancellation or a restart cannot lose an account.
    mutating func queueIntroductions() throws {
        let accounts = try SyncAccount.all(list.syncObjects("servers"))
        var results = [String: SyncRestoreResult]()
        for account in accounts where sessionEpochs?[account.id] == nil {
            let manual = account.person == nil || unverified?[account.id] == account.join ||
                keyChecks?[account.id] == account.join
            let status: SyncRestoreResult.Status = manual ? .manual : .pending
            results[account.id] = .init(join: account.join, status: status)
        }
        restoration = results.isEmpty ? nil : results
    }
}

extension SyncStore {
    func reviewedImport(local: SyncJSON, remote: SyncJSON) async throws -> SyncJSON {
        let members = try SyncAccount.all(remote.syncObjects("servers"))
        let offline = try SyncAccount.all(local.syncObjects("servers"))
        func current() throws -> SyncImportReview? {
            let saved = usesKeychain ? try AccountStore.shared.accounts() : []
            return SyncImportReview(members: members, offline: offline, hasLocalData: hasLocalData,
                                    saved: saved, verifiedServer: Self.matchServer)
        }
        guard let review = try current() else { return remote }
        guard let prompt = SyncImportPrompt.current else { throw SyncFailure.changed }
        try await prompt.confirm(review)
        guard canReceiveDevice, try current() == review else { throw SyncFailure.changed }
        return review.combinesLists ? try SyncMerge.importLocal(local: local, remote: remote) : remote
    }

    var restoringAccounts: [SyncAccount] {
        accounts.filter { account in vault?.restoration?[account.id]?.join == account.join }
    }

    /// The label and available actions must describe the current membership,
    /// even when a newer server snapshot arrived while the sheet was open.
    func restoreStatus(for account: SyncAccount) -> SyncRestoreResult.Status? {
        guard let state = vault, let result = state.restoration?[account.id], result.join == account.join else {
            return nil
        }
        if result.status == .denied { return .denied }
        if state.unverified?[account.id] == account.join || state.keyChecks?[account.id] == account.join {
            return .review
        }
        if result.status == .connected && state.sessionEpochs?[account.id] == nil { return .manual }
        if result.status == .manual && account.person == nil { return .address }
        return result.status
    }

    func passwordOnly(_ account: SyncAccount) -> Bool {
        servers.first { $0.mergeText("server_id") == account.server }?.mergeText("sign_in") == "password"
    }

    /// A restored address can coexist with a working login obtained outside
    /// Sync. That login is usable locally, but never proves a restore or
    /// changes the session epoch used to sign in, remove or approve devices.
    func outstandingSignIn(for account: SyncAccount, verifiedLocalLogin: Bool) -> SyncRestoreResult.Status? {
        guard let status = restoreStatus(for: account), status != .connected else { return nil }
        if (status == .address || status == .manual), account.person == nil,
           verifiedLocalLogin, passwordOnly(account) { return nil }
        return status
    }

    /// Only a new verified session for the requested membership can finish
    /// a manual restoration. An older session can still be cached after a
    /// provider asks the user to renew it.
    func beginRestoreSignIn(_ account: SyncAccount, address: String, saved: [Account]) throws {
        guard var state = vault, var result = state.restoration?[account.id], result.join == account.join else { return }
        if restoreStatus(for: account) == .connected { return }
        guard restoreStatus(for: account)?.canSignInDirectly == true else { throw SyncFailure.changed }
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
            guard var result = state.restoration?[account.id] else { continue }
            if result.status == .connected,
               restoredLogin(account, saved: saved, verifiedServer: verifiedServer) == nil {
                state.restoration?[account.id] = .init(join: account.join, status: .manual)
                changed = true
                continue
            }
            guard let request = result.signIn else { continue }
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
            // The new server session can approve the pending device key.
            // Until the server accepts that key, its request is still pending.
            if result.status != .approval {
                state.restoration?[account.id] = .init(join: account.join, status: .connected)
            }
        }
        if changed { try save(state) }
    }

    @discardableResult
    func introduce(_ account: SyncAccount) async throws -> SyncFailure? {
        guard let prior = restoreStatus(for: account), prior.canRetry else { throw SyncFailure.changed }
        let failure: SyncFailure?
        do {
            if prior == .pending || prior == .offline, usesKeychain {
                // Never replace a signed-in local login, or take over a
                // paired tablet account, as an automatic side effect of restore.
                let saved = try AccountStore.shared.accounts()
                if saved.contains(where: { login in
                    login.serverUserId == account.account && (login.tvOwner != nil || login.isSignedIn) &&
                        (account.contains(login.origin) || Self.matchServer(login) == account.server) &&
                        (login.tvOwner != nil || login.epoch != vault?.sessionEpochs?[account.id])
                }) { throw SyncFailure.renewSignIn }
            }
            if prior == .approval, vault?.sessionEpochs?[account.id] != nil {
                // The user signed in here to approve this key. Keep that
                // direct session instead of overwriting the active login.
                guard vault?.keys[account.id] != nil,
                      let direct = restoredLogin(account, saved: try AccountStore.shared.accounts(),
                                                 verifiedServer: Self.matchServer) else {
                    throw SyncFailure.renewSignIn
                }
                try await newSession(local: direct, synced: account)
            } else {
                try await newSession(synced: account)
            }
            failure = nil
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            failure = error as? SyncFailure ?? .unavailable
        }
        guard var state = vault, state.restoration?[account.id]?.join == account.join,
              accounts.contains(where: { $0.id == account.id && $0.join == account.join })
        else { return .changed }
        var status = failure.map(SyncRestoreResult.status(for:)) ?? .connected
        if prior == .approval && status == .offline { status = .approval }
        state.restoration?[account.id] = SyncRestoreResult(join: account.join, status: status)
        try save(state)
        return failure
    }

    /// Take the store for one account at a time. The queue outlives the
    /// sheet when someone opens a ready account. A device or record change
    /// cancels it via SyncStore.vault. Backgrounding also ends the proof.
    func resumeIntroductions(keepForRetry: Bool = true) {
        guard activeRestore == nil else { return }
        let pending = restoringAccounts.filter { restoreStatus(for: $0) == .pending }
        activeRestore = Task {
            defer {
                if !Task.isCancelled {
                    activeRestore = nil
                    if !keepForRetry || !restoringAccounts.contains(where: { restoreStatus(for: $0)?.canRetry == true }) {
                        passkeyApproval = nil
                    }
                }
            }
            for account in pending {
                guard !Task.isCancelled else { return }
                await runWhenIdle {
                    guard restoreStatus(for: account) == .pending,
                          restoringAccounts.contains(where: { $0.id == account.id && $0.join == account.join })
                    else { return }
                    try await introduce(account)
                }
                if failure != nil { return }
                await Task.yield()
            }
        }
    }

    func pauseIntroductions() async {
        let previous = activeRestore
        activeRestore = nil
        previous?.cancel()
        await previous?.value
    }

    func endRestore() {
        activeRestore?.cancel()
        activeRestore = nil
        passkeyRetry = nil
        passkeyApproval = nil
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
            get throws { try SyncCrypto.appKey(secret).commitment.syncHash.prefix(16).syncEncoded }
        }

        func proof(challenge: String, tokenHash: String) throws -> SyncJSON {
            let bytes = Data("silo-sync-v2.open.\(challenge).\(record.syncEncoded).\(tokenHash)".utf8)
            let key = try SyncCrypto.appKey(secret)
            return ["type": "app-key", "record_id": record.syncEncoded,
                    "kid": key.commitment.syncHash.prefix(16).syncEncoded, "sig": try key.sign(bytes).syncEncoded]
        }
    }

    // The published transfer text still begins with silo-app-key-v1. Keep
    // the storage slot separate so an old backup can't supply a v2 seed.
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.siloserver.sync.transfer",
         kSecAttrAccount as String: "silo-app-key-v2",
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
