#if !os(tvOS)
import CryptoKit
import Foundation

extension Dictionary where Key == String, Value == Any {
    // Match GET /account/me and the grant protocol. Unknown wire roles
    // cannot authorize signed writes or third-party grants.
    var syncAccountRole: APIv2AccountRole? {
        (self["role"] as? String).map(APIv2AccountRole.init(wireValue:))
    }
}

extension SyncAccount {
    var skippedSettingsKey: String {
        "sync.profile.skipped." + Data((id + "/" + join).utf8).syncHash.syncEncoded
    }
}

struct SyncProfilesAPI {
    let target: SyncAccount
    let transport: SyncTransport
    let headers: [String: String]
    let signed: Bool
    var loginEpoch: UUID? = nil
    var expectedLogin: SyncLoginSelection? = nil
    var skippedKey: String { target.skippedSettingsKey }

    static func sameLogin(_ local: Account, _ current: Account?) -> Bool {
        guard let current, current.isSignedIn else { return false }
        return local.localAccountId == current.localAccountId && local.serverId == current.serverId &&
            local.origin == current.origin && local.serverUserId == current.serverUserId && local.epoch == current.epoch
    }

    static func matches(_ local: Account, target: SyncAccount, expectedLogin: SyncLoginSelection?) -> Bool {
        local.isSignedIn && target.contains(local.origin) && local.serverUserId == target.account &&
            (expectedLogin?.matches(local) ?? true)
    }

    func checkLogin() throws {
        guard let expectedLogin else { return }
        guard let current = try AccountStore.shared.account(expectedLogin.id, onServer: expectedLogin.server),
              Self.matches(current, target: target, expectedLogin: expectedLogin) else { throw SyncFailure.changed }
    }

    @MainActor static func connect(_ target: SyncAccount, expectedLogin: SyncLoginSelection? = nil) async throws -> Self {
        guard SyncStore.shared.vault?.unverified?[target.id] != target.join else { throw SyncFailure.renewSignIn }
        guard let local = try AccountStore.shared.accounts().first(where: {
            matches($0, target: target, expectedLogin: expectedLogin)
        }) else { throw expectedLogin == nil ? SyncFailure.identity : SyncFailure.changed }
        func revalidate(token: String? = nil) throws {
            let current = try AccountStore.shared.account(local.localAccountId, onServer: local.serverId)
            guard sameLogin(local, current), expectedLogin == nil || current?.tvOwner == nil, token == nil || current?.accessToken == token,
                  SyncStore.shared.vault?.unverified?[target.id] != target.join else { throw SyncFailure.changed }
        }
        let transport = try await target.connect(key: false, preferred: local.origin, credentialOrigin: local.origin)
        let info = try await transport.request("GET", "/api/v2/auth/keys/capability")
        guard info["profile_set_v2"] as? Bool == true else { throw SyncFailure.unsupported }
        guard info["server_id"] as? String == target.server else { throw SyncFailure.identity }
        try revalidate()
        let fresh = await HTTPClient.shared.freshAccessToken(serverId: local.serverId, localAccountId: local.localAccountId)
        guard let token = fresh.token else { throw SyncFailure.unavailable }
        try revalidate(token: token)
        let headers = ["Authorization": "Bearer " + token]
        let me = try await transport.request("GET", "/api/v2/account/me", headers: headers)
        try revalidate(token: token)
        guard me["id"] as? String == target.account else { throw SyncFailure.identity }
        let keyed = info["state"] as? String == "available" && info["profile_set"] as? Bool == true
        // A signed change is only ever made for the v2 suites, never downgraded.
        if keyed && target.person != nil && me.syncAccountRole == .user { try SyncSignIn.requireSuites(info) }
        let signed = target.person != nil && me.syncAccountRole == .user && keyed
        return Self(target: target, transport: transport, headers: headers, signed: signed, loginEpoch: local.epoch,
                    expectedLogin: expectedLogin)
    }

    func read(_ list: SyncJSON, review: Bool = false) async throws -> SyncProfiles {
        let manifest = try await transport.request("GET", "/api/v2/settings/contract", headers: headers)
        var excluded = Set<String>()
        for definition in try manifest.syncObjects("definitions") {
            let key = try definition.syncString("key")
            if let flag = definition["server_local"] {
                guard let value = flag as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw SyncFailure.malformed }
                if value.boolValue { excluded.insert(key) }
            }
        }
        let held = try await SyncProfilesTexts.decode(SyncProfilesRead.shared.read(self))
        var draft = try SyncProfiles(account: target, list: list, held: held, excluded: excluded, review: review)
        if target.consent == true, draft.active, draft.members.allSatisfy({ $0["awaiting_libraries"] is Bool }) {
            let waiting = draft.members.contains {
                draft.selection.contains($0.sharedID) && $0["awaiting_libraries"] as? Bool == true
            }
            await SyncLibraryReminders.shared.set(target, waiting: waiting)
        }
        try checkLogin()
        draft.loginEpoch = loginEpoch
        draft.skippedSettings = Set(UserDefaults.standard.stringArray(forKey: skippedKey) ?? [])
        return draft
    }

    func verify(_ id: String, pin: String) async throws -> String {
        try await Self.verify(id, pin: pin, transport: transport, headers: headers)
    }

    static func verify(_ id: String, pin: String, transport: SyncTransport, headers: [String: String]) async throws -> String {
        guard !id.isEmpty, id.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil, SyncProfiles.validPIN(pin)
        else { throw SyncFailure.profilePINRequired }
        let result = try await transport.request("POST", "/api/v2/profiles/\(id)/verify-pin",
                                                 headers: headers, body: ["pin": pin])
        guard result["valid"] as? Bool == true else { throw SyncFailure.profilePINRequired }
        return try result.syncString("profile_token")
    }

    func verifyMain(_ draft: SyncProfiles, pin: String) async throws -> [String: String] {
        guard let main = draft.members.first ?? draft.locals.first(where: { $0["is_primary"] as? Bool == true })
        else { throw SyncFailure.changed }
        var auth = headers
        auth["X-Profile-Id"] = main.localID
        if main["has_pin"] as? Bool == true {
            auth["X-Profile-Token"] = try await verify(main.localID, pin: pin)
        }
        return auth
    }

    func put(_ draft: SyncProfiles, verified: [String: String]?) async throws -> SyncJSON {
        var body = try draft.body()
        if let verified, verified["Authorization"] != headers["Authorization"] { throw SyncFailure.identity }
        var auth = verified ?? headers
        if signed, let person = target.person {
            let challenge = try await transport.request("POST", "/api/v2/auth/keys/challenge", body: [:])
            guard try challenge.syncString("server_id") == target.server else { throw SyncFailure.identity }
            let now = try challenge.syncNumber("server_time")
            body["purpose"] = "profile-set"
            body["server_id"] = target.server
            body["account_id"] = target.account
            body["challenge"] = try challenge.syncBytes("challenge", 32).syncEncoded
            body["iat"] = now
            body["exp"] = now + 120
            let key = try SyncSigningKey(seed: person)
            let payload = try body.syncData.syncEncoded
            let message = Data("\(SyncCrypto.protocolName).profile-set.\(payload)".utf8)
            body = ["payload": payload, "kid": key.kid, "sig": try key.sign(message).syncEncoded]
            auth = [:]
        } else if verified == nil {
            auth = try await verifyMain(draft, pin: "")
        }
        try checkLogin()
        return try await transport.request("PUT", "/api/v2/profiles/set", headers: auth, body: body)
    }
}

extension SyncStore {
    func profileList() throws -> SyncJSON {
        guard let vault else { throw SyncFailure.storage }
        return try vault.list
    }

    func profileReview(_ target: SyncAccount, expectedLogin: SyncLoginSelection? = nil) async throws -> SyncProfiles {
        try await refreshIfAvailable()
        guard let current = accounts.first(where: { $0.id == target.id && $0.join == target.join })
        else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(current, expectedLogin: expectedLogin)
        return try await api.read(profileList(), review: true)
    }

    func chooseSeparate(_ target: SyncAccount, pin: String, expectedLogin: SyncLoginSelection? = nil) async throws {
        try await refresh()
        let original = try profileList()
        let revision = try original.syncNumber("version")
        var entry = try original.profileAccount(target)
        guard (entry["uses_profiles"] as? Bool) == target.consent else { throw SyncFailure.changed }
        entry.markProfile("uses_profiles", false)
        if target.consent == true {
            entry.markProfile("profile_detach", true)
            entry.markProfile("profile_matches", [String: String]())
            entry.markProfile("profile_selection", [String]())
            entry.markProfile("profile_deletions", [String: String]())
        }
        try await edit { list, _ in
            if let expectedLogin {
                guard let current = try AccountStore.shared.account(expectedLogin.id, onServer: expectedLogin.server),
                      SyncProfilesAPI.matches(current, target: target, expectedLogin: expectedLogin)
                else { throw SyncFailure.changed }
            }
            guard try list.syncNumber("version") == revision else { throw SyncFailure.changed }
            try list.replaceProfileAccount(target, entry)
            return [:]
        }
        if target.consent == true {
            guard let current = accounts.first(where: { $0.id == target.id }) else { throw SyncFailure.changed }
            let api = try await SyncProfilesAPI.connect(current)
            let draft = try await api.read(profileList())
            let verified = api.signed ? nil : try await api.verifyMain(draft, pin: pin)
            try await deliver(api, draft, verified: verified)
        }
    }

    func retryProfiles(_ target: SyncAccount, pin: String) async throws {
        try await refreshIfAvailable()
        guard let account = accounts.first(where: { $0.id == target.id && $0.join == target.join })
        else { throw SyncFailure.changed }
        let list = try profileList()
        let entry = try list.profileAccount(account)
        guard account.consent == true || entry["profile_detach"] as? Bool == true else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(account)
        let draft = try await api.read(list)
        let verified = try await api.verifyMain(draft, pin: pin)
        try await syncProfiles(verifiedFor: account.id, verified: verified)
    }

    func applyProfiles(_ review: SyncProfiles, pin: String, accept: Bool,
                       expectedLogin: SyncLoginSelection? = nil) async throws {
        let (draft, verified) = try await commitProfiles(review, pin: pin, accept: accept, expectedLogin: expectedLogin)
        try await syncProfiles(verifiedFor: draft.account.id, verified: verified, approved: draft.edits,
                               localClears: draft.approvedLocalClears, expectedLogin: expectedLogin)
    }

    /// Enrollment reports only this destination. Other participants receive
    /// the committed list through the usual reconciliation pass.
    func applyEnrollmentProfiles(_ review: SyncProfiles, pin: String, expectedLogin: SyncLoginSelection,
                                 accept: Bool = false) async throws -> SyncEnrollmentProfileOutcome {
        let (draft, verified) = try await commitProfiles(review, pin: pin, accept: accept, expectedLogin: expectedLogin)
        try await syncProfiles(verifiedFor: draft.account.id, verified: verified, approved: draft.edits,
                               localClears: draft.approvedLocalClears, expectedLogin: expectedLogin, only: draft.account)
        return SyncLibraryReminders.shared.contains(draft.account) ? .awaitingLibraries : .synced
    }

    func retryEnrollmentProfiles(_ account: SyncAccount, pin: String,
                                 expectedLogin: SyncLoginSelection) async throws -> SyncEnrollmentProfileOutcome {
        try await refreshIfAvailable()
        guard let current = try Self.profileDestinations(in: verifiedAccounts, only: account).first else {
            throw SyncFailure.changed
        }
        let api = try await SyncProfilesAPI.connect(current, expectedLogin: expectedLogin)
        let draft = try await api.read(profileList())
        let verified = try await api.verifyMain(draft, pin: pin)
        try await syncProfiles(verifiedFor: current.id, verified: verified, expectedLogin: expectedLogin, only: current)
        return SyncLibraryReminders.shared.contains(current) ? .awaitingLibraries : .synced
    }

    private func commitProfiles(_ review: SyncProfiles, pin: String, accept: Bool,
                                expectedLogin: SyncLoginSelection?) async throws -> (SyncProfiles, [String: String]) {
        try await refreshIfAvailable()
        var draft = review
        guard verifiedAccounts.contains(where: {
            $0.id == draft.account.id && $0.join == draft.account.join && $0.person == draft.account.person
        }) else { throw SyncFailure.changed }
        guard expectedLogin == nil || draft.loginEpoch == expectedLogin?.epoch else { throw SyncFailure.changed }
        let api = try await SyncProfilesAPI.connect(draft.account, expectedLogin: expectedLogin)
        let read = try await api.read(profileList())
        guard try read.held.syncData == draft.held.syncData, read.excluded == draft.excluded,
              read.revision == draft.revision else { throw SyncFailure.changed }
        let mainWasEdited = read.members.first?.profileChanges.contains("pin") == true
        let recoveringMain = draft.items.first?.requiresPINRecovery == true && draft.recoverySource(draft.main) != nil
        let currentPIN = ((accept && mainWasEdited) || recoveringMain) && pin.isEmpty ? draft.newPIN[draft.main] ?? "" : pin
        let verified = try await api.verifyMain(read, pin: currentPIN)
        try Task.checkCancellation()
        if !accept && draft.sensitive {
            let edited = Set(draft.members.filter { $0.profileChanges.contains("pin") }.map(\.sharedID))
            draft.newPIN = draft.newPIN.filter { !edited.contains($0.key) }
            draft.clearPIN.subtract(edited)
        }
        if accept {
            guard draft.deleted.isEmpty else { throw SyncFailure.changed }
            for member in draft.members where member.profileChanges.contains("pin") && draft.selection.contains(member.sharedID) {
                if member["has_pin"] as? Bool == true {
                    guard !draft.clearPIN.contains(member.sharedID) else { throw SyncFailure.changed }
                    if member.sharedID == draft.main {
                        draft.newPIN[member.sharedID] = currentPIN
                    } else {
                        _ = try await api.verify(member.localID, pin: draft.newPIN[member.sharedID] ?? "")
                    }
                } else if !draft.clearPIN.contains(member.sharedID) { throw SyncFailure.changed }
            }
        }
        for item in draft.items where item.requiresPINRecovery && draft.selection.contains(item.sharedID) {
            let id = item.sharedID
            guard !draft.clearPIN.contains(id), let source = draft.recoverySource(id) else { continue }
            if !accept && source.profileChanges.contains("pin") { continue }
            let digits = id == draft.main ? currentPIN : draft.newPIN[id] ?? ""
            guard !digits.isEmpty else { continue }
            if id != draft.main && !source.profileChanges.contains("pin") {
                _ = try await api.verify(source.localID, pin: digits)
            }
            try draft.recordVerifiedPIN(digits, for: id)
        }
        try draft.fold(accept: accept)
        try draft.prepareChoice()
        try await edit(offline: true) { list, _ in
            try api.checkLogin()
            try draft.commit(to: &list)
            return [:]
        }
        return (draft, verified)
    }

    /// Fold ordinary edits on every participating source before the first upload.
    /// A new edits token or a stale base always requires a fresh read.
    func syncProfiles(verifiedFor id: String? = nil, verified: [String: String]? = nil, approved: String? = nil,
                      localClears: [String: String] = [:], expectedLogin: SyncLoginSelection? = nil,
                      only destination: SyncAccount? = nil) async throws {
        try await refreshIfAvailable()
        var ready = [(SyncProfilesAPI, SyncProfiles)]()
        var failed: Error?
        let targets = try Self.profileDestinations(in: accounts, only: destination)
        for target in targets {
            try Task.checkCancellation()
            do {
                let list = try profileList()
                let entry = try list.profileAccount(target)
                guard target.consent == true || entry["profile_detach"] as? Bool == true else {
                    if destination != nil { throw SyncFailure.changed }
                    continue
                }
                let api = try await SyncProfilesAPI.connect(target, expectedLogin: target.id == id ? expectedLogin : nil)
                var draft = try await api.read(list)
                if !draft.disconnect && !draft.edits.isEmpty && !(target.id == id && approved == draft.edits) {
                    guard draft.active, !draft.sensitive || draft.deleted.isSubset(of: Set(draft.pending.keys)) &&
                            draft.members.allSatisfy({ $0.profileChanges.isEmpty }) else { throw SyncFailure.changed }
                    guard draft.base <= (try draft.profiles.syncNumber("version")) else { throw SyncFailure.changed }
                    try draft.fold(accept: false)
                    try Task.checkCancellation()
                    try await edit(offline: true) { list, _ in
                        try api.checkLogin()
                        try draft.commit(to: &list)
                        return [:]
                    }
                }
                ready.append((api, draft))
            } catch { failed = error }
        }
        for (api, read) in ready {
            do {
                try Task.checkCancellation()
                try await refreshIfAvailable()
                let list = try profileList()
                guard try list.profileAccount(read.account).syncData == read.entry.syncData else { throw SyncFailure.changed }
                var draft = try SyncProfiles(account: read.account, list: list, held: read.held, excluded: read.excluded, review: false)
                draft.skippedSettings = read.skippedSettings
                if read.account.id == id { draft.approvedLocalClears = localClears }
                try api.checkLogin()
                try await deliver(api, draft, verified: read.account.id == id ? verified : nil)
            } catch { failed = error }
        }
        if let failed { throw failed }
    }

    static func profileDestinations(in accounts: [SyncAccount], only target: SyncAccount?) throws -> [SyncAccount] {
        guard let target else { return accounts }
        guard let current = accounts.first(where: {
            $0.id == target.id && $0.join == target.join && $0.person == target.person && $0.consent == true
        }) else { throw SyncFailure.changed }
        return [current]
    }

    private func deliver(_ api: SyncProfilesAPI, _ draft: SyncProfiles, verified: [String: String]?) async throws {
        guard verifiedAccounts.contains(where: {
            $0.id == draft.account.id && $0.join == draft.account.join && $0.person == draft.account.person &&
                ($0.consent == true || draft.disconnect)
        }) else { throw SyncFailure.changed }
        let version = try draft.profiles.syncNumber("version")
        try draft.requireProtectedDestinations()
        if !draft.disconnect && draft.active && draft.base == version && draft.edits.isEmpty && draft.pending.isEmpty {
            let missing = draft.items.filter { item in
                guard let ref = item["picture"] as? String, ref.hasPrefix("sha256:") else { return false }
                return draft.members.contains { $0.sharedID == item.sharedID && $0["picture"] as? String != ref } &&
                    !(draft.held["overrides"] as? [SyncJSON] ?? []).contains {
                        $0.sharedID == item.sharedID && $0["field"] as? String == "picture"
                    }
            }
            try await copyProfilePictures(draft, to: api, ids: missing.map(\.sharedID), verified: verified)
            return
        }
        guard draft.disconnect || draft.alreadyDeleted || draft.base < version else { throw SyncFailure.changed }
        var entry = draft.entry
        var pictures = [String]()
        var waiting = false
        if (draft.active || !draft.disconnect) && !draft.alreadyDeleted {
            let refusal = "sync.profile.pin." + Data((draft.account.id + "/" + draft.account.join).utf8).syncHash.syncEncoded
            let stamps = draft.items.compactMap { item -> String? in
                guard draft.selection.contains(item.sharedID), (item["pin"] as? SyncJSON)?["set"] != nil else { return nil }
                return item.sharedID + ":" + ((item["changed"] as? [String: String])?["pin"] ?? "")
            }.sorted()
            let signature = Data(stamps.joined(separator: "|").utf8).syncHash.syncEncoded
            if verified == nil && !stamps.isEmpty && !draft.disconnect && UserDefaults.standard.string(forKey: refusal) == signature {
                throw SyncFailure.unavailable
            }
            let result: SyncJSON
            do {
                result = try await api.put(draft, verified: verified)
                UserDefaults.standard.removeObject(forKey: refusal)
            } catch {
                if !stamps.isEmpty, case let SyncFailure.server(status) = error, [403, 422, 429].contains(status) {
                    UserDefaults.standard.set(signature, forKey: refusal)
                }
                throw error
            }
            guard try result.syncNumber("version") == max(version, draft.base + 1) else { throw SyncFailure.changed }
            if !draft.disconnect {
                var matched = [String: String]()
                for row in try result.syncObjects("profiles") { matched[try row.syncString("sync_id")] = try row.syncString("id") }
                if draft.matches != matched { entry.markProfile("profile_matches", matched) }
                let children = Set(result["awaiting_libraries"] as? [String] ?? [])
                SyncLibraryReminders.shared.set(draft.account, waiting: !children.isDisjoint(with: draft.selection))
                pictures = result["awaiting_pictures"] as? [String] ?? []
                let skipped = try draft.skipped(result["skipped_settings"] as? [SyncJSON] ?? [])
                let outstanding = Set(draft.items.flatMap { item in
                    (item["settings"] as? [String: String] ?? [:]).map {
                        SyncProfiles.settingDigest(item.sharedID, key: $0.key, text: $0.value)
                    }
                })
                let ignored = draft.skippedSettings.intersection(outstanding).union(skipped)
                UserDefaults.standard.set(ignored.sorted(), forKey: api.skippedKey)
                waiting = (result["awaiting_pins"] as? [String])?.isEmpty == false || !skipped.isEmpty
            }
        }
        if draft.disconnect {
            entry.markProfile("profile_detach", false)
            SyncLibraryReminders.shared.set(draft.account, waiting: false)
            UserDefaults.standard.removeObject(forKey: api.skippedKey)
        }
        if !draft.pending.isEmpty { entry.markProfile("profile_deletions", [String: String]()) }
        if try entry.syncData != draft.entry.syncData {
            entry.markProfile("uses_profiles", !draft.disconnect)
            try await edit(offline: true) { list, _ in
                guard try list.profileAccount(draft.account).syncData == draft.entry.syncData else { throw SyncFailure.changed }
                try list.replaceProfileAccount(draft.account, entry)
                return [:]
            }
        }
        try await copyProfilePictures(draft, to: api, ids: pictures, verified: verified)
        if waiting { throw SyncFailure.unavailable }
    }
}
#endif
