#if !os(tvOS)
import AuthenticationServices
import Foundation
import Observation

@MainActor @Observable
final class SyncStore {
    static let shared = SyncStore()

    let usesKeychain: Bool
    // Injected by isolated tests for interrupted operations and version conflicts.
    typealias RecordRequest = @MainActor (SyncVault.Remote, String, [String: String], SyncJSON?) async throws -> SyncJSON
    var recordRequest: RecordRequest = { remote, method, headers, body in
        try await SyncTransport(remote.store).request(method, remote.path, headers: headers, body: body)
    }
    private let persist: ((SyncVault) throws -> Void)?
    private let credentialStore: AccountStore?
    @ObservationIgnored private(set) var vaultRevision: UInt64 = 0
    @ObservationIgnored var passkeyApproval: SyncPasskeyApproval?
    @ObservationIgnored var passkeyRetry: UUID?
    var activeRestore: Task<Void, Never>?
    var passkeyApprovalIncomplete = false
    private(set) var vault: SyncVault? {
        didSet {
            vaultRevision &+= 1
            if oldValue?.id != vault?.id || oldValue?.remote?.record != vault?.remote?.record ||
                oldValue?.remote?.store != vault?.remote?.store || oldValue?.remote?.token != vault?.remote?.token {
                endRestore()
                passkeyApprovalIncomplete = false
            }
        }
    }

    init(vault: SyncVault? = nil, credentialStore: AccountStore? = nil, persist: ((SyncVault) throws -> Void)? = nil) {
        usesKeychain = vault == nil
        self.vault = vault
        self.credentialStore = credentialStore ?? (persist == nil ? AccountStore.shared : nil)
        self.persist = persist
    }

    private var manualCanReviewAccount = false
    private var reviewPresenters = Set<UUID>()
    var canReviewAccount: Bool {
        get { manualCanReviewAccount || !reviewPresenters.isEmpty }
        set { manualCanReviewAccount = newValue }
    }

    func setAccountReviewPresenter(_ id: UUID, active: Bool) {
        if active {
            reviewPresenters.insert(id)
        } else {
            reviewPresenters.remove(id)
            if !canReviewAccount { resolveReview(.cancel) }
        }
    }
    var keyReview: SyncReplacement.Review?
    var identityReview: SyncAccountReview?
    private var cleanupScheduled = false
    @ObservationIgnored var openingTVReaders = Set<String>()
    @ObservationIgnored var checkingRevocations = Set<String>()
    private var reconciling = false
    var busy = false {
        didSet {
            if !busy && cleanupScheduled && self === SyncStore.shared {
                cleanupScheduled = false
                Task {
                    guard !self.busy else { self.cleanupScheduled = true; return }
                    self.busy = true
                    defer { self.busy = false }
                    // A cleanup pass must not erase a user action's failure.
                    try? await self.reconcile()
                }
            }
        }
    }
    var failure: SyncFailure?
    #if DEBUG
    // Only a stage and a numeric error code. Never include URLs, request bodies or system error descriptions.
    private var activationStep: String?
    private(set) var activationDiagnostic: String?

    static func activationCode(_ step: String, error: Error) -> String {
        if let failure = error as? SyncFailure {
            if case let .server(status) = failure { return "SYNC-\(step)-HTTP\(status)" }
            if case .rateLimited = failure { return "SYNC-\(step)-HTTP429" }
            return "SYNC-\(step)-\(failure)"
        }
        let value = error as NSError
        let type = switch value.domain {
        case ASAuthorizationError.errorDomain: "AUTH"
        case NSURLErrorDomain: "URL"
        case NSCocoaErrorDomain: "IO"
        case NSOSStatusErrorDomain: "OS"
        default: "E"
        }
        var code = "SYNC-\(step)-\(type)\(value.code)"
        if let cause = value.userInfo[NSUnderlyingErrorKey] as? NSError, cause.code != value.code {
            code += "/\(cause.code)"
        }
        return code
    }

    func recordActivationDiagnostic(_ error: Error) {
        guard !(error is CancellationError) else { return }
        activationDiagnostic = Self.activationCode(activationStep ?? "00", error: error)
    }
    #endif
    var incomingLink: String?
    var renewedLogin: SyncEnrollmentResume?
    var recoveryCode: String?
    var succeeded = false

    var enabled: Bool { vault?.remote != nil }
    var servers: [SyncJSON] { (try? vault?.list.syncObjects("servers")) ?? [] }
    var devices: [SyncJSON] { (try? vault?.list.syncObjects("devices")) ?? [] }
    var hasRecovery: Bool {
        (try? vault?.list.syncObjects("openers").contains { $0["type"] as? String == "recovery" }) == true
    }

    var hasPasskey: Bool {
        (try? vault?.list.syncObjects("openers").contains { $0["type"] as? String == "passkey" }) == true
    }

    func load() throws {
        if vault == nil { vault = try SyncVault.load() }
    }

    /// Foreground reconciliation may already own the store when a sheet
    /// appears. Wait only for the lifetime of the requesting view task.
    func runWhenIdle(_ operation: () async throws -> Void) async {
        while busy {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        await run(operation)
    }

    func run(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        #if DEBUG
        activationStep = nil
        activationDiagnostic = nil
        #endif
        failure = nil
        succeeded = false
        defer { busy = false }
        do {
            try load()
            try await operation()
            succeeded = !hasUnpublishedChanges && pendingSignOuts.isEmpty && pendingPasskeyRemovals.isEmpty
        } catch is CancellationError {
            return
        } catch {
            #if DEBUG
            if let activationStep { activationDiagnostic = Self.activationCode(activationStep, error: error) }
            #endif
            failure = error as? SyncFailure ?? .unavailable
        }
    }

    func save(_ state: SyncVault, requiring login: Account? = nil) throws {
        do {
            if let login, let credentialStore {
                // Serialize the last login check and the durable write. No
                // observation or injected callback runs under the account lock.
                let writeFile = persist == nil
                try AccountStore.withCredentialLock {
                    guard let current = try credentialStore.account(login.localAccountId, onServer: login.serverId),
                          current.isSignedIn, current.epoch == login.epoch, current.origin == login.origin,
                          current.serverUserId == login.serverUserId, current.enrollmentReceipt == login.enrollmentReceipt
                    else { throw SyncFailure.changed }
                    if writeFile { try state.save() }
                }
            } else if persist == nil {
                try state.save()
            }
            try persist?(state)
        } catch is CocoaError { throw SyncFailure.storage }
        if state.departures?.keys.contains(where: { vault?.departures?[$0] == nil }) == true {
            cleanupScheduled = true
        } else if !reconciling {
            if vault?.keyChecks != state.keyChecks { cleanupScheduled = true }
            if vault?.listBytes != state.listBytes, let list = try? state.list,
               list.mergeMap("removed").values.contains(where: { ($0 as? [SyncJSON])?.isEmpty == false }) {
                cleanupScheduled = true
            }
        }
        vault = state
    }

    func markActivation(_ step: String?) {
        #if DEBUG
        activationStep = step
        #endif
    }

    func enable(at base: String,
                savedAccounts: () throws -> [Account] = { try AccountStore.shared.accounts() },
                post: @MainActor (SyncTransport, String, SyncJSON) async throws -> SyncJSON = {
                    try await $0.request("POST", $1, body: $2)
                }) async throws {
        markActivation("01")
        guard var state = vault, state.remote == nil else { throw SyncFailure.changed }
        guard base == SyncServices.selected.store else { throw SyncFailure.identity }
        let transport = try SyncTransport(base)
        markActivation("02")
        // Companion approvals and offline edits can save even while the
        // settings screen is busy. Never replace their newer snapshot.
        let revision = vaultRevision
        if !state.pending.isEmpty {
            // A login may have been installed just before a restart. Recover
            // it first and require review of any change to the chosen list.
            try await flushPending(savedAccounts: savedAccounts)
            guard revision == vaultRevision else { throw SyncFailure.changed }
            // The remaining stages have no matching saved login. The user
            // confirmed setup without them. Drop them only in the snapshot
            // committed on success, never on a failed creation attempt.
            for (scope, data) in state.pending {
                let work = try JSONDecoder().decode(SyncEnrollment.self, from: data)
                guard work.record == nil, work.deviceID == state.id else { throw SyncFailure.changed }
                state.pending[scope] = nil
            }
        }
        let options = try await post(transport, "/v1/records/options", [:])
        guard revision == vaultRevision else { throw SyncFailure.changed }
        markActivation("03")
        let creationPath = try SyncTransport.creationPath(options)
        let id = try options.syncBytes("record_id", 16)
        let challenge = try options.syncString("challenge")
        let secret = try Data.syncRandom()
        let signing = try SyncCrypto.appKey(secret)
        let point = signing.commitment
        let proof = Data("silo-sync-v2.opener.\(challenge).\(id.syncEncoded)".utf8)
        let remote = try SyncVault.Remote(store: base, record: id, token: .syncRandom(),
                                          wrappingKey: Data.syncRandom(64),
                                          listKey: .syncRandom(), epoch: 1, version: 1, appSecret: secret)
        var list = try state.list
        let wrapSecret = try list.syncBytes("wrap_secret", 32)
        markActivation("04")
        let (opener, registration) = try remote.makeOpener(
            type: "app-key", id: point.syncHash.prefix(16).syncEncoded, secret: secret, wrapSecret: wrapSecret,
            proof: ["challenge": challenge, "public_key": point.syncEncoded,
                    "sig": signing.sign(proof).syncEncoded], device: state.id)
        markActivation("05")
        var devices = try list.syncObjects("devices")
        let own = devices.first { $0["id"] as? String == state.id }
        devices.removeAll { $0["id"] as? String == state.id }
        devices.append(try remote.device(state.id, current: own, kind: SyncPlatform.personalDeviceKind))
        list["devices"] = devices
        list["openers"] = [opener]
        list["version"] = try list.syncNumber("version") + 1
        markActivation("06")
        let body: SyncJSON = try ["record_id": id.syncEncoded, "opener": registration, "sealed_list": remote.seal(list),
                                  "device": remote.deviceCopy(wrapSecret)]
        markActivation("07")
        let created = try await Self.createRecord(at: base, challenge: options.syncBytes("challenge"),
                                                  body: body) { request in
            guard revision == vaultRevision else { throw SyncFailure.changed }
            return try await post(transport, creationPath, request)
        }
        guard revision == vaultRevision else { throw SyncFailure.changed }
        markActivation("08")
        guard try created.syncBytes("record_id", 16) == id, try created.syncNumber("version") == 1,
              try created.syncNumber("key_epoch") == 1 else { throw SyncFailure.identity }
        markActivation("09")
        try state.adopt(list, remote: remote)
        markActivation("10")
        try save(state)
        if usesKeychain { try? SyncPlatformTransfer.store(remote) }
        markActivation(nil)
    }

    var hasUnpublishedChanges: Bool {
        vault?.publication != nil || vault?.pending.isEmpty == false
    }

    // A delivered invitation waits for a viewer. Retry its delivery or
    // expiry cleanup, without polling its status throughout that wait.
    var hasRetryableSyncWork: Bool {
        if hasUnpublishedChanges || hasRetryableRemovalWork { return true }
        guard let state = vault, let remote = state.remote, state.uncertainDelete == nil else { return false }
        if state.skippedOpeners?.isEmpty == false || !pendingNotices.isEmpty { return true }
        if state.passkeyRetirements?.contains(where: { state.sessionEpochs?[$0.accountID] != nil }) == true { return true }
        if state.tvOffers?.values.contains(where: { !$0.delivered || $0.expiry <= Date() || !$0.matchesApproval }) == true { return true }
        func belongsToRecord(_ data: Data) -> Bool {
            guard let draft = try? data.syncObject else { return false }
            return draft["record"] as? String == remote.record.syncEncoded && draft["store"] as? String == remote.store
        }
        return state.tvPendingReaders?.values.contains(where: belongsToRecord) == true ||
            state.tvReservations?.values.contains(where: belongsToRecord) == true
    }

    @ObservationIgnored private var lastRead: (record: Data, time: ContinuousClock.Instant)?
    var shouldReadOnOpen: Bool {
        guard let remote = vault?.remote else { return false }
        guard let lastRead, lastRead.record == remote.record else { return true }
        return lastRead.time.duration(to: .now) >= .seconds(60)
    }

    static func storeUnavailable(_ error: Error) -> Bool {
        if let url = error as? URLError { return url.code != .cancelled }
        if case .rateLimited = error as? SyncFailure { return true }
        if case .server(let code) = error as? SyncFailure { return code == 429 || code >= 500 }
        return false
    }

    func refreshIfAvailable() async throws {
        do { try await refresh() }
        catch where Self.storeUnavailable(error) { try Task.checkCancellation() }
    }

    /// A blocked server, stale account patch or full inbox must not starve
    /// cleanup on another account. Start with local work even after a 304.
    func reconcile() async throws {
        guard !reconciling else { return }
        reconciling = true
        cleanupScheduled = false
        defer { reconciling = false }
        var failure: Error?
        func attempt(_ action: () async throws -> Void) async throws {
            try Task.checkCancellation()
            do { try await action() }
            catch is CancellationError { throw CancellationError() }
            catch SyncFailure.storage { failure = SyncFailure.storage }
            catch { failure = failure ?? error }
        }
        try await attempt { try await detachDepartures() }
        try await attempt { try await refresh() }
        if let failure, !Self.storeUnavailable(failure) {
            try await settleDepartures()
            throw failure
        }
        try await attempt { try await flushPending() }
        try await attempt { try await settleDepartures() }
        if vault?.publication == nil && vault?.uncertainDelete == nil {
            try await attempt { try await settlePasskeyRetirements() }
            try await attempt { try await settleRemovedDevices() }
            try await attempt { try await deliverTVUpdates() }
            try await attempt { try await syncProfiles() }
        }
        if let failure { throw failure }
    }

    func refresh(force: Bool = false, settle: Bool = true, requireRecord: Bool = false,
                 requiringOpeners: Set<String> = []) async throws {
        guard var state = vault, let remote = state.remote else { return }
        var headers = remote.headers
        if !force && !requireRecord && requiringOpeners.isEmpty && state.uncertainDelete == nil {
            headers["If-None-Match"] = remote.headerForWrite["If-Match"]
        }
        let response = try await recordRequest(remote, "GET", headers, nil)
        if (requireRecord || !requiringOpeners.isEmpty) && response.isEmpty { throw SyncFailure.changed }
        guard vault?.listBytes == state.listBytes, vault?.remote?.version == remote.version,
              vault?.remote?.record == remote.record, let latest = vault else { throw SyncFailure.changed }
        state = latest
        if !response.isEmpty {
            let (updated, incoming) = try remote.open(response, secret: state.list.syncBytes("wrap_secret", 32))
            guard try incoming.syncObjects("devices").contains(where: {
                $0["id"] as? String == state.id && $0["token_hash"] as? String == remote.token.syncHash.syncEncoded
            }) else { throw SyncFailure.changed }
            // The outer record version and the encrypted list version
            // advance independently. Only a clean list is a committed floor.
            if state.publication == nil, try incoming.syncNumber("version") < state.list.syncNumber("version") {
                throw SyncFailure.changed
            }
            let list = try state.publication == nil ? incoming : SyncMerge.combine(local: state.list, remote: incoming)
            if try list.syncData == incoming.syncData { state.publication = nil }
            state.uncertainDelete = nil
            try state.adopt(list, remote: updated)
            try save(state)
            try await detachDepartures()
            if !requiringOpeners.isEmpty {
                // A lost rotation receipt can leave an opener named by the
                // encrypted list even though the store skipped its copy.
                let present = try Set(response.syncObjects("openers").map(SyncDeviceRemoval.openerID))
                guard requiringOpeners.isSubset(of: present) else { throw SyncFailure.changed }
            }
        }
        lastRead = (remote.record, .now)
        if settle {
            try await rekey()
            try await publish()
        }
    }

    // Even a local save that leaves listBytes unchanged can update pending
    // work. Never issue a PUT or commit an edit based on a superseded vault.
    private func admit(_ bytes: Data, revoking: Bool) async throws -> Data {
        let revision = vaultRevision
        let padded = try await SyncListCodec.admitSnapshot(bytes, revoking: revoking)
        try Task.checkCancellation()
        guard revision == vaultRevision else { throw SyncFailure.changed }
        return padded
    }

    private func publish() async throws {
        for attempt in 0..<4 {
            guard var state = vault, let pending = state.publication, var remote = state.remote else { return }
            guard state.uncertainDelete == nil else { throw SyncFailure.changed }
            let padded = try await admit(state.listBytes, revoking: pending == .removal)
            let body = try ["sealed_list": remote.sealAdmitted(padded)]
            do {
                let response = try await recordRequest(remote, "PUT", remote.headerForWrite, body)
                guard try response.syncNumber("version") == remote.version + 1,
                      vault?.listBytes == state.listBytes, vault?.remote?.version == remote.version,
                      let latest = vault else { throw SyncFailure.changed }
                state = latest
                remote.version += 1
                state.remote = remote
                state.publication = nil
                try save(state)
                return
            } catch SyncFailure.server(let code) where (code == 409 || code == 412) && attempt < 3 {
                try await refresh(force: true, settle: false)
                try await rekey()
            }
        }
    }

    /// Offline edits are ordinary mergeable list changes only. Registrations,
    /// approvals and writes with store side effects must succeed conditionally.
    func edit(revoking: Bool = false, offline: Bool = false, willWrite: () -> Void = {},
              _ apply: (inout SyncJSON, SyncVault) throws -> SyncJSON) async throws {
        if offline {
            guard var state = vault, state.uncertainDelete == nil else { throw SyncFailure.changed }
            var list = try state.list
            guard try apply(&list, state).isEmpty else { throw SyncFailure.changed }
            list["version"] = try list.syncNumber("version") + 1
            _ = try await admit(list.syncData, revoking: revoking)
            if state.remote != nil {
                state.publication = revoking || state.publication == .removal ? .removal : .ordinary
            }
            try state.adopt(list, remote: state.remote)
            try save(state)
            try await detachDepartures()
            do {
                try await rekey()
                try await publish()
            } catch where Self.storeUnavailable(error) { try Task.checkCancellation() }
            return
        }
        try await rekey()
        try await publish()
        for attempt in 0..<4 {
            if attempt > 0 { try await refresh(force: true) }
            guard var state = vault else { throw SyncFailure.storage }
            guard state.uncertainDelete == nil else { throw SyncFailure.changed }
            var list = try state.list
            var body = try apply(&list, state)
            list["version"] = try list.syncNumber("version") + 1
            let padded = try await admit(list.syncData, revoking: revoking)
            if var remote = state.remote {
                body["sealed_list"] = try remote.sealAdmitted(padded)
                do {
                    willWrite()
                    let result = try await recordRequest(remote, "PUT", remote.headerForWrite, body)
                    guard try result.syncNumber("version") == remote.version + 1,
                          vault?.listBytes == state.listBytes, vault?.remote?.version == remote.version,
                          let latest = vault else { throw SyncFailure.changed }
                    state = latest
                    remote.version += 1
                } catch SyncFailure.server(let code) where code == 409 || code == 412 { continue }
                state.remote = remote
            }
            try state.adopt(list, remote: state.remote)
            try save(state)
            return
        }
        throw SyncFailure.changed
    }

    struct RecoveryDraft {
        let record: Data
        let store: String
        let tokenHash: Data
        let protected: Bool
        let key: Data
        let item: String

        func belongs(to remote: SyncVault.Remote) -> Bool {
            record == remote.record && store == remote.store && tokenHash == remote.token.syncHash
        }
    }

    func prepareRecovery(password: String) throws -> RecoveryDraft {
        guard let remote = vault?.remote else { throw SyncFailure.changed }
        let raw = try Data.syncRandom()
        let normalized = password.precomposedStringWithCanonicalMapping
        guard password.isEmpty || (!normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                                   normalized.utf8.count <= 1024) else { throw SyncFailure.malformed }
        let version = password.isEmpty ? "v1" : "v2"
        let suffix = remote.store == SyncPlatform.hosted ? "" : "." + Data(remote.store.utf8).syncEncoded
        let item = "silo-recovery-\(version).\(remote.record.syncEncoded).\(raw.syncEncoded)\(suffix)"
        return RecoveryDraft(record: remote.record, store: remote.store, tokenHash: remote.token.syncHash,
                             protected: !password.isEmpty, key: raw, item: item)
    }

    func addRecovery(password: String, replacing: Bool = false, draft: RecoveryDraft? = nil,
                     id: Data? = nil, expectedOpener: String? = nil, willWrite: () -> Void = {}) async throws {
        let preview = try draft ?? prepareRecovery(password: password)
        guard let remote = vault?.remote, hasRecovery == replacing, preview.belongs(to: remote),
              preview.protected == !password.isEmpty else { throw SyncFailure.changed }
        let raw = preview.key
        let id = try id ?? Data.syncRandom(16)
        guard id.count == 16 else { throw SyncFailure.malformed }
        let secret = try await Task.detached {
            try password.isEmpty ? raw : SyncCrypto.recoverySecret(raw, record: remote.record, password: password)
        }.value
        try Task.checkCancellation()
        guard let active = vault?.remote, preview.belongs(to: active) else { throw SyncFailure.changed }
        let token = SyncCrypto.derive(secret, remote.record, "silo-sync-v1.recovery.token")
        if replacing {
            guard let previous = try vault?.list.syncObjects("openers").first(where: {
                $0["type"] as? String == "recovery"
            }) else { throw SyncFailure.changed }
            if let expectedOpener, previous["id"] as? String != expectedOpener { throw SyncFailure.changed }
            try await rekey(opener: "recovery/" + previous.syncString("id"), willWrite: willWrite, adding: { rotated, wrapping in
                guard preview.belongs(to: rotated) else { throw SyncFailure.changed }
                return try rotated.makeOpener(type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: wrapping,
                                              proof: ["token_hash": token.syncHash.syncEncoded])
            })
        } else {
            try await edit(willWrite: willWrite) { list, state in
                var openers = try list.syncObjects("openers")
                guard let current = state.remote, preview.belongs(to: current),
                      !openers.contains(where: { $0["type"] as? String == "recovery" })
                else { throw SyncFailure.changed }
                guard openers.count < 16 else { throw SyncPasskeyIssue.capacity }
                let (entry, registration) = try current.makeOpener(
                    type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: list.syncBytes("wrap_secret", 32),
                    proof: ["token_hash": token.syncHash.syncEncoded])
                openers.append(entry)
                list["openers"] = openers
                return ["add_openers": [registration]]
            }
        }
        guard let current = vault?.remote, preview.belongs(to: current) else { throw SyncFailure.changed }
        recoveryCode = preview.item
    }

    func recover(item: String, password: String) async throws {
        let parts = item.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ".")
        guard canReceiveDevice,
              [3, 4].contains(parts.count), ["silo-recovery-v1", "silo-recovery-v2"].contains(parts[0])
        else { throw SyncFailure.malformed }
        let id = try Data(syncEncoded: parts[1], length: 16)
        let raw = try Data(syncEncoded: parts[2], length: 32)
        let secret = try await Task.detached {
            try parts[0] == "silo-recovery-v1" ? raw : SyncCrypto.recoverySecret(raw, record: id, password: password)
        }.value
        try Task.checkCancellation()
        guard canReceiveDevice else { throw SyncFailure.changed }
        let base = try parts.count == 4 ? String(decoding: Data(syncEncoded: parts[3]), as: UTF8.self) : SyncPlatform.hosted
        guard base == SyncServices.selected.store else { throw SyncFailure.serviceMismatch }
        let transport = try SyncTransport(base)
        let token = SyncCrypto.derive(secret, id, "silo-sync-v1.recovery.token")
        let device = try Data.syncRandom()
        let record = try await transport.request("POST", "/v1/records/" + id.syncEncoded + "/open-recovery",
            headers: ["Sync-Recovery-Token": token.syncEncoded], body: ["device": ["token_hash": device.syncHash.syncEncoded]])
        try await attach(transport, record: record, id: id, device: device, secret: secret, type: "recovery")
    }

    func attach(_ transport: SyncTransport, record: SyncJSON, id: Data, device: Data,
                secret: Data, type: String, credential: String? = nil) async throws {
        guard let original = vault, canReceiveDevice else { throw SyncFailure.changed }
        passkeyApproval = nil
        let revision = vaultRevision
        var provisional = try SyncVault.Remote(store: transport.base, record: id, token: device,
                                               wrappingKey: Data.syncRandom(64),
                                               listKey: Data(), epoch: 0, version: 0,
                                               appSecret: type == "app-key" ? secret : nil)
        var response = record
        for _ in 0..<4 {
            var state = original
            var (remote, list) = try provisional.openWithOpener(response, secret: secret, type: type, credential: credential)
            let wrapSecret = try list.syncBytes("wrap_secret", 32)
            list = try await reviewedImport(local: state.list, remote: list)
            try Task.checkCancellation()
            guard revision == vaultRevision, canReceiveDevice, transport.base == SyncServices.selected.store else {
                throw SyncFailure.changed
            }
            var devices = try list.syncObjects("devices")
            if devices.contains(where: { $0["id"] as? String == state.id }) {
                state.id = try Data.syncRandom(16).syncEncoded
            }
            devices.append(try remote.device(state.id, kind: SyncPlatform.personalDeviceKind))
            list["devices"] = devices
            list["version"] = try list.syncNumber("version") + 1
            do {
                let result = try await transport.request("PUT", remote.path, headers: remote.headerForWrite,
                    body: ["sealed_list": remote.seal(list), "add_devices": [remote.deviceCopy(wrapSecret)]])
                guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
                remote.version += 1
            } catch SyncFailure.server(412) {
                provisional = remote
                response = try await transport.request("GET", provisional.path, headers: provisional.headers)
                continue
            }
            guard revision == vaultRevision, canReceiveDevice else { throw SyncFailure.changed }
            try state.adopt(list, remote: remote)
            try state.queueIntroductions()
            try save(state)
            try await detachDepartures()
            return
        }
        throw SyncFailure.changed
    }

    func delete(stop: Bool = false, keepKeys: Bool = true, expectedVersion: Int? = nil) async throws {
        guard var state = vault, let remote = state.remote else { throw SyncFailure.changed }
        var list = try state.list
        if stop {
            var servers = try list.syncObjects("servers")
            for i in servers.indices {
                var accounts = try servers[i].syncObjects("accounts")
                for j in accounts.indices {
                    accounts[j]["uses_profiles"] = false
                    for field in ["profile_selection", "profile_matches", "profile_deletions", "profile_detach", "profile_base_version"] {
                        accounts[j][field] = nil
                    }
                    if !keepKeys {
                        accounts[j]["person_key"] = nil
                        accounts[j]["person_public_key"] = nil
                    }
                }
                servers[i]["accounts"] = accounts
            }
            list["profiles"] = ["items": [SyncJSON](), "version": 0] as SyncJSON
            list["servers"] = servers
        }
        guard expectedVersion == nil || expectedVersion == remote.version,
              canDeleteSync else { throw SyncFailure.changed }
        if state.uncertainDelete != nil {
            try await refresh(force: true)
            throw SyncFailure.changed
        }
        var reviewed = vaultRevision
        try await revokePasskeyApprovalsForDelete(state, revision: &reviewed)
        guard reviewed == vaultRevision, canDeleteSync, let current = vault else { throw SyncFailure.changed }
        state = current
        passkeyApproval = nil
        // Persist the uncertainty before dispatch. A lost 204 and a device
        // losing access both look like a 404. Neither permits a blind retry.
        state.uncertainDelete = remote.version
        try save(state)
        let revision = vaultRevision
        do {
            _ = try await recordRequest(remote, "DELETE", remote.headerForWrite, nil)
        } catch {
            let stale = (error as? SyncFailure) == .server(412) || (error as? SyncFailure) == .server(428)
            try? await refresh(force: true)
            if stale { throw SyncFailure.changed }
            throw error
        }
        // A successful DELETE applies only to the vault that issued it.
        // Retain any newer local work and its deletion marker for review.
        guard revision == vaultRevision else { throw SyncFailure.changed }
        state.uncertainDelete = nil
        if stop && !keepKeys { state.keys = [:]; state.sessionEpochs = nil }
        state.pendingRecovery = nil
        state.restoration = nil
        state.pendingPasskeyApprovals = nil
        list["devices"] = [SyncJSON]()
        list["openers"] = [SyncJSON]()
        list["apps"] = [SyncJSON]()
        list["wrap_secret"] = try Data.syncRandom().syncEncoded
        state.pendingPersonKeys = nil
        state.replacements = nil
        state.skippedOpeners = nil
        state.tvOffers = nil
        state.tvNotes = nil
        state.tvPendingReaders = nil
        state.tvReservations = nil
        state.tvSealedEntries = nil
        recoveryCode = nil
        try state.adopt(list, remote: nil)
        try save(state)
        if usesKeychain { SyncPlatformTransfer.forget(remote) }
    }
}
#endif
