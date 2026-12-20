#if !os(tvOS)
import AuthenticationServices
import CryptoKit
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
    var rekeyRequest: @MainActor (SyncVault.Remote, SyncJSON) async throws -> SyncJSON = { remote, body in
        try await SyncTransport(remote.store).request("POST", remote.path + "/rekey",
                                                     headers: remote.headerForWrite, body: body)
    }
    private let persist: ((SyncVault) throws -> Void)?
    private let credentialStore: AccountStore?
    @ObservationIgnored private var vaultRevision: UInt64 = 0
    private(set) var vault: SyncVault? {
        didSet { vaultRevision &+= 1 }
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
    /// In memory only, for at most five minutes (cryptography.md, admin device approval).
    @ObservationIgnored var approvalSecret: SyncApprovalSecret?
    /// Departures whose passkey retirement waits for the main profile PIN.
    /// Kept in memory only; a reconcile finds them again after a restart.
    var departurePINRequired = Set<String>()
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
            succeeded = !hasUnpublishedChanges && pendingSignOuts.isEmpty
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
        // No new record while a registration with another one is unresolved.
        guard var state = vault, state.remote == nil, state.pendingAttach == nil else { throw SyncFailure.changed }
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
        let proof = Data("\(SyncCrypto.protocolName).opener.\(challenge).\(id.syncEncoded)".utf8)
        let remote = try SyncVault.Remote(store: base, record: id, token: .syncRandom(),
                                          wrappingKey: SyncKEMKey.generate().seed,
                                          listKey: .syncRandom(), epoch: 1, version: 1, appSecret: secret)
        var list = try state.list
        let wrapSecret = try list.syncBytes("wrap_secret", 32)
        markActivation("04")
        let (opener, registration) = try remote.makeOpener(
            type: "app-key", id: signing.kid, secret: secret, wrapSecret: wrapSecret,
            proof: ["challenge": challenge, "public_key": signing.commitment.syncEncoded,
                    "sig": signing.sign(proof).syncEncoded], device: state.id)
        markActivation("05")
        var devices = try list.syncObjects("devices")
        let own = devices.first { $0["id"] as? String == state.id }
        devices.removeAll { $0["id"] as? String == state.id }
        devices.append(try remote.device(state.id, current: own))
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
        if vault?.passkeyRetirements?.isEmpty == false || vault?.appKeyRotation != nil || vault?.pendingAttach != nil { return true }
        guard let state = vault, let remote = state.remote, state.uncertainDelete == nil else { return false }
        if state.skippedOpeners?.isEmpty == false || !pendingNotices.isEmpty { return true }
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
        try await attempt { try await resolvePendingAttach() }
        try await attempt { try await detachDepartures() }
        try await attempt { try await refresh() }
        if let failure, !Self.storeUnavailable(failure) {
            try await settleDepartures()
            throw failure
        }
        try await attempt { try await flushPending() }
        try await attempt { try await finishAppKeyRotation() }
        try await attempt { try await settlePasskeyRetirements() }
        try await attempt { try await settleDepartures() }
        if vault?.publication == nil && vault?.uncertainDelete == nil {
            try await attempt { try await settleRemovedDevices() }
            try await attempt { try await deliverTVUpdates() }
            try await attempt { try await syncProfiles() }
        }
        if let failure { throw failure }
    }

    func refresh(force: Bool = false, settle: Bool = true, requireRecord: Bool = false) async throws {
        guard var state = vault, let remote = state.remote else { return }
        var headers = remote.headers
        if !force && state.uncertainDelete == nil { headers["If-None-Match"] = remote.headerForWrite["If-Match"] }
        let response = try await recordRequest(remote, "GET", headers, nil)
        if requireRecord && response.isEmpty { throw SyncFailure.changed }
        guard let latest = vault, latest.id == state.id, latest.remote == remote, latest.listBytes == state.listBytes,
              latest.publication == state.publication, latest.uncertainDelete == state.uncertainDelete,
              latest.pendingRecovery == state.pendingRecovery else { throw SyncFailure.changed }
        state = latest
        if !response.isEmpty {
            let (updated, incoming) = try remote.open(response, secret: state.list.syncBytes("wrap_secret", 32))
            let point = try remote.wrapping.publicKey.syncEncoded
            let hash = remote.token.syncHash.syncEncoded
            let id = state.id
            func authorized(_ list: SyncJSON) -> Bool {
                list.mergeRows("devices").contains {
                    $0.mergeText("id") == id && $0.mergeText("token_hash") == hash && $0.mergeText("wrap_key") == point
                } && !list.mergeMap("removed").mergeRows("devices").contains { $0.mergeText("id") == id }
            }
            // The local copy cannot put this device back into the record.
            guard authorized(incoming) else { throw SyncFailure.changed }
            let stale = try incoming.syncNumber("version") < state.list.syncNumber("version")
            // Recovery probes must observe the server's actual state. Otherwise
            // merge even at equal list versions: two writers may have observed
            // different removals before this record version was assigned.
            let probing = state.uncertainDelete != nil || state.pendingRecovery != nil
            let list: SyncJSON
            if probing && state.publication != nil {
                // An older snapshot may already contain both a pending kit
                // change and offline edits. Preserve the edits only if merging
                // leaves the store's answer about the recovery opener intact.
                guard state.uncertainDelete == nil, !stale || updated.epoch == remote.epoch else { throw SyncFailure.changed }
                list = try state.mergeForPublication(incoming)
                func recovery(_ copy: SyncJSON) throws -> [Data] {
                    try copy.syncObjects("openers").filter { $0.mergeText("type") == "recovery" }.map { try $0.syncData }
                }
                let observed = try recovery(incoming)
                guard observed.count <= 1, try recovery(list) == observed else { throw SyncFailure.changed }
            } else {
                if stale && probing { throw SyncFailure.changed }
                list = try probing ? incoming : state.mergeForPublication(incoming)
            }
            guard authorized(list) else { throw SyncFailure.changed }
            state.uncertainDelete = nil
            try state.adopt(list, remote: updated)
            try save(state)
            try await detachDepartures()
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
            guard state.uncertainDelete == nil, pending != .rekey else { throw SyncFailure.changed }
            let padded = try await admit(state.listBytes, revoking: pending == .removal)
            let body = try ["sealed_list": remote.sealAdmitted(padded)]
            do {
                let response = try await recordRequest(remote, "PUT", remote.headerForWrite, body)
                guard try response.syncNumber("version") == remote.version + 1,
                      let latest = vault, latest.listBytes == state.listBytes, latest.remote == remote,
                      latest.publication == pending, latest.uncertainDelete == nil else { throw SyncFailure.changed }
                state = latest
                remote.version += 1
                state.remote = remote
                state.publication = nil
                try save(state)
                return
            } catch SyncFailure.server(let code) where (code == 409 || code == 412) && attempt < 3 {
                try await refresh(force: true, settle: false, requireRecord: true)
                guard let latest = vault?.remote, latest.record == remote.record, latest.version > remote.version
                else { throw SyncFailure.changed }
                try await rekey()
            }
        }
    }

    /// Offline edits are ordinary mergeable list changes only. Registrations,
    /// approvals and writes with store side effects must succeed conditionally.
    func edit(revoking: Bool = false, offline: Bool = false,
              _ apply: (inout SyncJSON, SyncVault) throws -> SyncJSON) async throws {
        if offline {
            guard var state = vault, state.uncertainDelete == nil, state.pendingRecovery == nil
            else { throw SyncFailure.changed }
            var list = try state.list
            guard try apply(&list, state).isEmpty else { throw SyncFailure.changed }
            list["version"] = try list.syncNumber("version") + 1
            _ = try await admit(list.syncData, revoking: revoking)
            if state.remote != nil, state.publication != .rekey {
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
            guard state.uncertainDelete == nil, state.publication != .rekey else { throw SyncFailure.changed }
            var list = try state.list
            var body = try apply(&list, state)
            list["version"] = try list.syncNumber("version") + 1
            let padded = try await admit(list.syncData, revoking: revoking)
            if var remote = state.remote {
                body["sealed_list"] = try remote.sealAdmitted(padded)
                do {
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
        let protected: Bool
        let key: Data
        let item: String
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
        return RecoveryDraft(record: remote.record, protected: !password.isEmpty, key: raw, item: item)
    }

    func addRecovery(password: String, replacing: Bool = false, draft: RecoveryDraft? = nil,
                     id: Data? = nil, expectedOpener: String? = nil) async throws {
        let preview = try draft ?? prepareRecovery(password: password)
        guard let remote = vault?.remote, hasRecovery == replacing, preview.record == remote.record,
              preview.protected == !password.isEmpty else { throw SyncFailure.changed }
        let raw = preview.key
        let id = try id ?? Data.syncRandom(16)
        guard id.count == 16 else { throw SyncFailure.malformed }
        let secret = try await Task.detached {
            try password.isEmpty ? raw : SyncCrypto.recoverySecret(raw, record: remote.record, password: password)
        }.value
        let token = SyncCrypto.derive(secret, remote.record, "silo-sync-v1.recovery.token")
        if replacing {
            guard let previous = try vault?.list.syncObjects("openers").first(where: {
                $0["type"] as? String == "recovery"
            }) else { throw SyncFailure.changed }
            if let expectedOpener, previous["id"] as? String != expectedOpener { throw SyncFailure.changed }
            try await rekey(opener: "recovery/" + previous.syncString("id")) { rotated, wrapping in
                try rotated.makeOpener(type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: wrapping,
                                        proof: ["token_hash": token.syncHash.syncEncoded])
            }
        } else {
            try await edit { list, state in
                var openers = try list.syncObjects("openers")
                guard let current = state.remote, !openers.contains(where: { $0["type"] as? String == "recovery" })
                else { throw SyncFailure.changed }
                let (entry, registration) = try current.makeOpener(
                    type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: list.syncBytes("wrap_secret", 32),
                    proof: ["token_hash": token.syncHash.syncEncoded])
                openers.append(entry)
                list["openers"] = openers
                return ["add_openers": [registration]]
            }
        }
        recoveryCode = preview.item
    }

    func recover(item: String, password: String) async throws {
        // A retry first settles an earlier unanswered registration.
        if try await resolvePendingAttach() { return }
        let parts = item.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ".")
        guard canReceiveDevice,
              [3, 4].contains(parts.count), ["silo-recovery-v1", "silo-recovery-v2"].contains(parts[0])
        else { throw SyncFailure.malformed }
        let id = try Data(syncEncoded: parts[1], length: 16)
        let raw = try Data(syncEncoded: parts[2], length: 32)
        let secret = try await Task.detached {
            try parts[0] == "silo-recovery-v1" ? raw : SyncCrypto.recoverySecret(raw, record: id, password: password)
        }.value
        let base = try parts.count == 4 ? String(decoding: Data(syncEncoded: parts[3]), as: UTF8.self) : SyncPlatform.hosted
        guard base == SyncServices.selected.store else { throw SyncFailure.serviceMismatch }
        let transport = try SyncTransport(base)
        let token = SyncCrypto.derive(secret, id, "silo-sync-v1.recovery.token")
        let device = try Data.syncRandom()
        let record = try await transport.request("POST", "/v1/records/" + id.syncEncoded + "/open-recovery",
            headers: ["Sync-Recovery-Token": token.syncEncoded], body: ["device": ["token_hash": device.syncHash.syncEncoded]])
        try await attach(transport, record: record, id: id, device: device, secret: secret, type: "recovery")
    }

    /// `opened` sees the list exactly as the opener opened it, verified and
    /// before any local account is merged in.
    func attach(_ transport: SyncTransport, record: SyncJSON, id: Data, device: Data,
                secret: Data, type: String, credential: String? = nil,
                transfer: SyncAppKeyRotation? = nil,
                opened: (SyncJSON) -> Void = { _ in }) async throws {
        guard var state = vault, canReceiveDevice else { throw SyncFailure.changed }
        let provisional = try SyncVault.Remote(store: transport.base, record: id, token: device,
                                           wrappingKey: SyncKEMKey.generate().seed,
                                           listKey: Data(), epoch: 0, version: 0,
                                           appSecret: type == "app-key" ? secret : nil)
        var response = record
        for _ in 0..<4 {
            guard let opener = try response.syncObjects("openers").first(where: {
                $0["type"] as? String == type && (credential == nil || $0["id"] as? String == credential)
            }) else { throw SyncFailure.identity }
            guard ["passkey", "app-key", "recovery"].contains(type) else { throw SyncFailure.malformed }
            let boxKey = SyncCrypto.derive(secret, id, "silo-sync-v2.opener." + type)
            let box = try SyncCrypto.open(opener.syncBytes("box", SyncCrypto.boxLength), key: boxKey,
                                          aad: Data("silo-sync-v1.opener-key".utf8))
            guard box.count == SyncCrypto.kemSeedLength + SyncCrypto.kemPublicKeyLength + 32 else { throw SyncFailure.identity }
            let pair = try SyncKEMKey(seed: Data(box.prefix(SyncCrypto.kemSeedLength)))
            guard pair.publicKey == Data(box.dropFirst(SyncCrypto.kemSeedLength).prefix(SyncCrypto.kemPublicKeyLength))
            else { throw SyncFailure.identity }
            let wrapSecret = Data(box.suffix(32))
            var (remote, list) = try provisional.open(response, secret: wrapSecret, opener: pair,
                                                       wrapped: opener.syncBytes("wrapped", SyncCrypto.wrappedLength))
            let openerID = try opener.syncString("id")
            guard try list.syncObjects("openers").contains(where: {
                $0["type"] as? String == type && $0["id"] as? String == openerID &&
                    $0["public_key"] as? String == pair.publicKey.syncEncoded
            }) else { throw SyncFailure.identity }
            opened(list)
            let incoming = list
            if hasLocalData { list = try SyncMerge.importLocal(local: state.list, remote: incoming) }
            let rotate = SyncVault.needsRotation(list, since: incoming)
            var devices = try list.syncObjects("devices")
            if devices.contains(where: { $0["id"] as? String == state.id }) {
                state.id = try Data.syncRandom(16).syncEncoded
            }
            devices.append(try remote.device(state.id))
            list["devices"] = devices
            list["version"] = try list.syncNumber("version") + 1
            // A rekey must precede all other writes if a local removal survived
            // import. Persist before either request so an interrupted rekey
            // can still be followed by the PUT that registers our token.
            guard var staged = vault, staged.remote == nil, staged.pendingAttach == nil,
                  staged.listBytes == state.listBytes else { throw SyncFailure.changed }
            let pending = SyncPendingAttach(attempt: UUID(), remote: remote, deviceID: state.id, wrapSecret: wrapSecret,
                                            local: state.listBytes, transfer: transfer, needsPromotion: rotate)
            let body = try rotate ? remote.rotate(&list) : [
                "sealed_list": remote.seal(list), "add_devices": [remote.deviceCopy(wrapSecret)]
            ] as SyncJSON
            staged.pendingAttach = pending
            try save(staged)
            do {
                if rotate {
                    let result = try await rekeyRequest(remote, body)
                    guard try result.syncNumber("version") == remote.version + 1,
                          try result.syncNumber("key_epoch") == remote.epoch else { throw SyncFailure.changed }
                    guard try await resolvePendingAttach() else { throw SyncFailure.changed }
                    return
                }
                let result = try await recordRequest(remote, "PUT", remote.headerForWrite, body)
                guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
                remote.version += 1
            } catch SyncFailure.server(412) {
                // A promotion conflict can follow a successful rekey.
                if rotate, try await resolvePendingAttach() { return }
                try clearPendingAttach(pending)
                response = try await recordRequest(provisional, "GET", provisional.headers, nil)
                continue
            } catch SyncFailure.server(let status) where (400..<500).contains(status) && status != 408 && status != 429 {
                if !rotate { try clearPendingAttach(pending) }
                throw SyncFailure.server(status)
            }
            try adoptAttached(list, remote: remote, pending: pending)
            try await detachDepartures()
            return
        }
        throw SyncFailure.changed
    }

    /// Settles a registration whose answer was lost. Answers true when the
    /// store confirms it: this device is in the store's list with its exact
    /// device ID, token hash and wrapping key, and the list then is adopted.
    /// A registration the store never took is cleared, so opening can start over.
    @discardableResult
    func resolvePendingAttach(read: (@MainActor (SyncVault.Remote) async throws -> SyncJSON)? = nil) async throws -> Bool {
        guard let pending = vault?.pendingAttach else { return false }
        let provisional = pending.remote
        let fetch: @MainActor (SyncVault.Remote) async throws -> SyncJSON = read ?? { remote in
            try await SyncTransport(remote.store).request("GET", remote.path, headers: remote.headers)
        }
        let response: SyncJSON
        do {
            response = try await fetch(provisional)
        } catch SyncFailure.server(let status) where [401, 403, 404, 410].contains(status) {
            // The provisional token reads nothing: the PUT never made it lasting.
            try clearPendingAttach(pending)
            return false
        }
        // Only a valid record with an explicit null can establish that this
        // token did not receive a copy. Keep the attempt on malformed replies.
        guard try response.syncBytes("record_id", 16) == provisional.record,
              try response.syncNumber("version") >= provisional.version,
              try response.syncNumber("key_epoch") >= provisional.epoch else { throw SyncFailure.changed }
        if response["device_wrapped"] is NSNull {
            try clearPendingAttach(pending)
            return false
        }
        var (remote, list) = try provisional.open(response, secret: pending.wrapSecret)
        let hash = provisional.token.syncHash.syncEncoded
        let wrapKey = try provisional.wrapping.publicKey.syncEncoded
        guard try list.syncObjects("devices").contains(where: {
            $0["id"] as? String == pending.deviceID && $0["token_hash"] as? String == hash &&
                $0["wrap_key"] as? String == wrapKey
        }) else {
            try clearPendingAttach(pending)
            return false
        }
        if pending.needsPromotion {
            guard remote.epoch > provisional.epoch, vault?.pendingAttach == pending else { throw SyncFailure.changed }
            let held = try Set(response.syncObjects("openers").map(SyncDeviceRemoval.openerID))
            let skipped = try Set(list.syncObjects("openers").map(SyncDeviceRemoval.openerID)).subtracting(held)
            if !skipped.isEmpty {
                try SyncDeviceRemoval.apply(to: &list, own: pending.deviceID, removing: nil,
                                            openers: skipped, now: SyncPlatform.now)
                list["version"] = try list.syncNumber("version") + 1
                let rotation = try remote.rotate(&list)
                let answer = try await rekeyRequest(remote, rotation)
                guard try answer.syncNumber("version") == remote.version + 1,
                      try answer.syncNumber("key_epoch") == remote.epoch,
                      try answer.syncObjects("skipped_openers").isEmpty else { throw SyncFailure.changed }
                remote.version += 1
            }
            let body: SyncJSON = try ["sealed_list": remote.seal(list),
                                      "add_devices": [remote.deviceCopy(pending.wrapSecret)]]
            let result = try await recordRequest(remote, "PUT", remote.headerForWrite, body)
            guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
            remote.version += 1
        }
        try adoptAttached(list, remote: remote, pending: pending)
        try await detachDepartures()
        return true
    }

    func clearPendingAttach(_ pending: SyncPendingAttach) throws {
        guard var state = vault, state.pendingAttach == pending else { return }
        state.pendingAttach = nil
        try save(state)
    }

    /// Adopts a confirmed registration on the latest vault. Local edits made
    /// since the PUT was built are merged in and published, and a transfer
    /// rotation starts in the same save.
    private func adoptAttached(_ list: SyncJSON, remote: SyncVault.Remote, pending: SyncPendingAttach) throws {
        guard var state = vault, state.pendingAttach == pending, state.remote == nil else { throw SyncFailure.changed }
        var adopted = list
        if state.listBytes != pending.local {
            adopted = try SyncMerge.importLocal(local: state.list, remote: list)
            if try adopted.syncData != list.syncData {
                state.publication = SyncVault.needsRotation(adopted, since: list) ? .rekey : .ordinary
            }
        }
        state.id = pending.deviceID
        state.pendingAttach = nil
        if let transfer = pending.transfer { state.appKeyRotation = transfer }
        try state.adopt(adopted, remote: remote)
        try state.queueIntroductions()
        try save(state)
    }

    func delete(stop: Bool = false, keepKeys: Bool = true, expectedVersion: Int? = nil,
                pins: [String: String] = [:]) async throws {
        guard let snapshot = vault?.remote else { throw SyncFailure.changed }
        // An uncertain earlier DELETE is first resolved by the forced read
        // below, never retried and never preceded by new server work.
        if vault?.uncertainDelete == nil {
            guard expectedVersion == nil || expectedVersion == snapshot.version, canTurnOffSync else { throw SyncFailure.changed }
            // Deleting the record removes every passkey opener with it. Their
            // approval tags are retired first, and nothing is deleted until each
            // server confirms (server-api.md, `PUT /auth/keys/passkey-approval`).
            try await retirePasskeysBeforeDeletion(pins: pins)
        }
        guard var state = vault, let remote = state.remote, remote.record == snapshot.record,
              state.uncertainDelete != nil || remote.version == snapshot.version else { throw SyncFailure.changed }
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
              canTurnOffSync else { throw SyncFailure.changed }
        if state.uncertainDelete != nil {
            try await refresh(force: true)
            throw SyncFailure.changed
        }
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
        state.pendingApprovalKeys = nil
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
