#if !os(tvOS)
import Foundation

enum SyncPasskeyIssue: Error {
    case duplicate, capacity, uncertain
}

struct SyncPasskeyNote: Codable, Equatable {
    let binding: Data
    var nickname: String?
    var verifiedAt: Date?
    var securityKey: Bool?

    // A credential ID is unique within a relying party. Also bind the note to
    // the exact opener so a replaced credential never inherits verification.
    static func binding(_ opener: SyncJSON, remote: SyncVault.Remote) throws -> Data {
        try Data(remote.store.utf8).syncHash + remote.record + opener.syncData.syncHash
    }
}

struct SyncPasskeyEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let addedAt: Date?
    let note: SyncPasskeyNote

    var verified: Bool { note.verifiedAt != nil }
    var securityKey: Bool? { note.securityKey }
}

struct SyncBackupReminder: Codable, Equatable {
    let store: String
    let record: Data
    var due: Date?
    var secondDevice: Bool

    func isDue(now: Date, personalDevices: Int) -> Bool {
        (due.map { now >= $0 } ?? false) || (secondDevice && personalDevices > 1)
    }

    mutating func acknowledge(now: Date, personalDevices: Int) {
        if let due, now >= due { self.due = nil }
        if personalDevices > 1 { secondDevice = false }
    }
}

extension SyncVault {
    mutating func reconcileBackupMetadata(in list: SyncJSON, remote: Remote?) {
        guard let remote else {
            passkeyNotes = nil
            backupReminder = nil
            return
        }
        let openers = list.mergeRows("openers")
        if let notes = passkeyNotes {
            let active = openers.filter { $0.mergeText("type") == "passkey" }
            let retained = notes.filter { id, note in
                active.contains { $0.mergeText("id") == id && (try? SyncPasskeyNote.binding($0, remote: remote)) == note.binding }
            }
            passkeyNotes = retained.isEmpty ? nil : retained
        }
        if let reminder = backupReminder, reminder.record != remote.record || reminder.store != remote.store ||
            openers.contains(where: { ["passkey", "recovery"].contains($0.mergeText("type")) }) {
            backupReminder = nil
        }
    }

    var registeredPasskeys: [SyncPasskeyEntry] {
        guard let remote, let entries = try? list.syncObjects("openers") else { return [] }
        let sorted = entries.filter { $0.mergeText("type") == "passkey" }.sorted {
            ($0.mergeText("added_at"), $0.mergeText("id")) < ($1.mergeText("added_at"), $1.mergeText("id"))
        }
        let formatter = SyncDeviceWork.formatter
        return sorted.enumerated().compactMap { index, item in
            guard let id = try? item.syncString("id"),
                  !(skippedOpeners ?? []).contains("passkey/" + id),
                  let binding = try? SyncPasskeyNote.binding(item, remote: remote) else { return nil }
            let stored = passkeyNotes?[id]
            let note = stored.flatMap { $0.binding == binding ? $0 : nil } ?? SyncPasskeyNote(binding: binding)
            let name = note.nickname ?? AppLanguage.string(.siloSyncPasskeyName(LocaleFormat.integer(index + 1)))
            let date = formatter.date(from: item.mergeText("added_at"))
            return SyncPasskeyEntry(id: id, name: name, addedAt: date, note: note)
        }
    }
}

/// Freeze the list and the verified alternatives the person saw. An unrelated
/// device registration or a backup disappearing requires a fresh review.
struct SyncBackupReview: Equatable {
    let record: Data
    let store: String
    let version: Int
    let device: String
    let listHash: Data
    let keys: [SyncPasskeyEntry]
    let kitID: String?

    init?(_ state: SyncVault) {
        guard let remote = state.remote, state.uncertainDelete == nil,
              (state.skippedOpeners ?? []).isEmpty, let openers = try? state.list.syncObjects("openers") else { return nil }
        record = remote.record
        store = remote.store
        version = remote.version
        device = state.id
        listHash = state.listBytes.syncHash
        keys = state.registeredPasskeys
        kitID = openers.first { $0.mergeText("type") == "recovery" }?["id"] as? String
    }

    func canRemove(_ entry: SyncPasskeyEntry) -> Bool {
        keys.contains(entry) && (kitID != nil || keys.contains { $0.id != entry.id && $0.verified })
    }

    var openerIDs: Set<String> {
        var result = Set(keys.map { "passkey/" + $0.id })
        if let kitID { result.insert("recovery/" + kitID) }
        return result
    }

    func requireCurrent(_ state: SyncVault) throws {
        guard Self(state) == self else { throw SyncFailure.changed }
    }
}

extension SyncStore {
    var registeredPasskeys: [SyncPasskeyEntry] { vault?.registeredPasskeys ?? [] }

    var recoveryDate: Date? {
        guard let item = try? vault?.list.syncObjects("openers").first(where: { $0.mergeText("type") == "recovery" })
        else { return nil }
        return SyncDeviceWork.formatter.date(from: item.mergeText("added_at"))
    }

    var recoveryNeedsAttention: Bool { enabled && !hasPasskey && !hasRecovery }

    private var personalDeviceCount: Int {
        devices.filter { ["phone", "computer", "tablet"].contains($0.mergeText("kind")) && $0["token_hash"] != nil }.count
    }

    var backupReminderDue: Bool {
        guard recoveryNeedsAttention, let state = vault, state.pendingRecovery == nil, state.uncertainDelete == nil,
              let reminder = state.backupReminder, state.remote?.record == reminder.record,
              state.remote?.store == reminder.store else { return false }
        return reminder.isDue(now: Date(), personalDevices: personalDeviceCount)
    }

    func dismissBackupReminder(now: Date = Date()) throws {
        guard recoveryNeedsAttention, var state = vault, let remote = state.remote else { return }
        var reminder = state.backupReminder ?? SyncBackupReminder(
            store: remote.store, record: remote.record, due: now.addingTimeInterval(3 * 86_400), secondDevice: true
        )
        guard reminder.store == remote.store, reminder.record == remote.record else { throw SyncFailure.changed }
        reminder.acknowledge(now: now, personalDevices: personalDeviceCount)
        state.backupReminder = reminder
        try save(state)
    }

    var backupAtCapacity: Bool { ((try? vault?.list.syncObjects("openers").count) ?? 0) >= 16 }

    func validatePasskeyRegistration(id: String, remote: SyncVault.Remote, in state: SyncVault) throws {
        guard let current = state.remote, current.store == remote.store, current.record == remote.record,
              current.token == remote.token, state.pendingRecovery == nil, state.uncertainDelete == nil
        else { throw SyncFailure.changed }
        let openers = try state.list.syncObjects("openers")
        guard !openers.contains(where: { $0.mergeText("type") == "passkey" && $0.mergeText("id") == id })
        else { throw SyncPasskeyIssue.duplicate }
        guard openers.count < 16 else { throw SyncPasskeyIssue.capacity }
    }

    func rememberPasskey(id: String, record: Data, securityKey: Bool, verified: Bool) throws {
        guard var state = vault, state.remote?.record == record,
              let key = state.registeredPasskeys.first(where: { $0.id == id }) else { throw SyncFailure.changed }
        var note = key.note
        note.securityKey = securityKey
        if verified { note.verifiedAt = Date() }
        state.passkeyNotes = (state.passkeyNotes ?? [:]).merging([id: note]) { _, new in new }
        state.backupReminder = nil
        try save(state)
    }

    func renamePasskey(_ entry: SyncPasskeyEntry, to value: String) throws {
        guard var state = vault, state.registeredPasskeys.contains(entry) else { throw SyncFailure.changed }
        let name = SyncDevicePeer.display(value)
        guard !name.isEmpty, !state.registeredPasskeys.contains(where: { $0.id != entry.id && $0.name == name })
        else { throw SyncPasskeyIssue.duplicate }
        var note = entry.note
        note.nickname = name
        state.passkeyNotes = (state.passkeyNotes ?? [:]).merging([entry.id: note]) { _, new in new }
        try save(state)
    }

    /// The device's authenticated GET contains the exact opener and wrapped
    /// key. Decrypt that copy in isolation. POST /open would register a device.
    func verifyPasskey(_ entry: SyncPasskeyEntry, securityKey: Bool) async throws {
        guard let state = vault, let remote = state.remote, state.registeredPasskeys.contains(entry)
        else { throw SyncFailure.changed }
        let transport = try SyncTransport(remote.store)
        let options = try await transport.request("POST", "/v1/open/options", body: [:])
        let provider = try SyncPasskeys(options, base: remote.store, securityKey: securityKey)
        let id = try Data(syncEncoded: entry.id)
        let assertion: SyncPasskeys.Assertion
        do {
            assertion = try await provider.assert(credential: id)
            guard assertion.userID == remote.record, assertion.credentialID == id else { throw SyncFailure.identity }
            let response = try await recordRequest(remote, "GET", remote.headers, nil)
            try verifyPasskeyCopy(entry, remote: remote, response: response, secret: assertion.secret)
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch SyncFailure.changed {
            try await refresh(force: true, settle: false)
            throw SyncFailure.changed
        } catch {
            // A key that failed to open the current record cannot count as
            // the only fallback when removing another credential.
            if !Self.storeUnavailable(error), var live = vault, entry.verified, live.registeredPasskeys.contains(entry) {
                live.passkeyNotes?[entry.id]?.verifiedAt = nil
                try save(live)
            }
            throw error
        }
        try Task.checkCancellation()
        try rememberPasskey(id: entry.id, record: remote.record, securityKey: securityKey, verified: true)
        await updatePasskeyApproval(record: remote.record, credential: id, secret: assertion.secret)
    }

    func verifyPasskeyCopy(_ entry: SyncPasskeyEntry, remote: SyncVault.Remote,
                           response: SyncJSON, secret: Data) throws {
        let (opened, _) = try remote.openWithOpener(response, secret: secret, type: "passkey", credential: entry.id)
        guard let current = vault?.remote, current.store == opened.store, current.record == opened.record,
              opened.version == current.version, current.token == opened.token, current.listKey == opened.listKey,
              registeredPasskeys.contains(entry) else { throw SyncFailure.changed }
    }

    func removePasskey(_ entry: SyncPasskeyEntry, review: SyncBackupReview, locale: Locale) async throws {
        guard review.canRemove(entry) else { throw SyncFailure.changed }
        try await SyncAuthPolicy.unlock(locale: locale)
        try await refresh(force: true, requiringOpeners: review.openerIDs.subtracting(["passkey/" + entry.id]))
        try Task.checkCancellation()
        guard let state = vault, state.pendingRecovery == nil else { throw SyncFailure.changed }
        try review.requireCurrent(state)
        let credential = try Data(syncEncoded: entry.id)
        try await rekey(opener: "passkey/" + entry.id, reviewed: { state in
            guard state.pendingRecovery == nil else { throw SyncFailure.changed }
            try review.requireCurrent(state)
        })
        guard let updated = vault, let result = SyncBackupReview(updated), result.store == review.store,
              result.record == review.record, result.version > review.version,
              !result.keys.contains(where: { $0.id == entry.id }),
              result.keys.contains(where: { $0.verified }) || result.kitID != nil
        else { throw SyncFailure.changed }
        if entry.securityKey != true {
            await SyncPasskeys.reportRetired(credential, store: result.store)
        }
        // This removal is already confirmed. A later failure to save a
        // server receipt leaves the durable work for the next reconcile.
        try? await settlePasskeyRetirements()
    }
}
#endif
