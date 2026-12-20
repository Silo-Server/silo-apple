#if !os(tvOS)
import Foundation

struct SyncAccount: Identifiable, Codable {
    let server: String
    let name: String
    let address: String
    let routes: [SyncAddress]?
    let pin: Data?
    let account: String
    let username: String
    let role: String?
    let join: String
    let created: String?
    var person: Data?
    let personKeyID: String?
    let consent: Bool?

    var id: String { "\(server)/\(account)" }

    var displayLabel: String {
        Self.label(username: username, server: ServerIdentity.usable(name) ?? server)
    }

    static func label(username: String?, server: String) -> String {
        guard let username = ServerIdentity.usable(username) else { return server }
        return username + " · " + server
    }

    init(server row: SyncJSON, account entry: SyncJSON) throws {
        server = try row.syncString("server_id")
        name = row["name"] as? String ?? server
        account = try entry.syncString("account_id")
        username = entry["name"] as? String ?? account
        role = entry["role"] as? String
        join = entry["added_at"] as? String ?? SyncMerge.earliest
        created = entry["account_created_at"] as? String
        consent = entry["uses_profiles"] as? Bool
        pin = try (row["tls_pin"] as? String).map { try Data(syncEncoded: $0, length: 32) }
        let candidates = try row.syncObjects("addresses").map(SyncAddress.init).sorted {
            if $0.reached != $1.reached { return $0.reached }
            if $0.pinned != $1.pinned { return $0.pinned }
            return $0.url < $1.url
        }
        address = candidates.first?.url ?? ""
        routes = candidates
        if entry["person_key"] != nil || entry["person_public_key"] != nil {
            let secret = try entry.syncBytes("person_key", 32)
            let commitment = try SyncSigningKey(seed: secret).commitment
            let kid = commitment.syncHash.prefix(16).syncEncoded
            let retired = entry["retired_person_key_ids"] as? [String] ?? []
            guard try entry.syncBytes("person_public_key", 32) == commitment,
                  !retired.contains(kid) else { throw SyncFailure.identity }
            person = secret
            personKeyID = kid
        } else {
            person = nil
            personKeyID = nil
        }
    }

    static func all(_ servers: [SyncJSON]) throws -> [Self] {
        try servers.flatMap { server in
            try server.syncObjects("accounts").map { try Self(server: server, account: $0) }
        }
    }
}

/// Consent is specific to the key seen on this server, the selected
/// login and the current membership. A new consent always makes a new key.
struct SyncReplacement: Codable {
    struct Review: Codable, Equatable {
        let scope: String
        let epoch: UUID
        let join: String?
        let serverKey: String
    }
    let review: Review
    let key: Data

    static func decision(_ held: String?, proposed: String, scope: String, epoch: UUID, join: String?,
                         confirmed: Review?) throws -> Review? {
        guard let held, held != proposed else { return nil }
        let review = Review(scope: scope, epoch: epoch, join: join, serverKey: held)
        guard confirmed == review else { throw SyncFailure.personKeyConflict }
        return review
    }
}

/// Keep the same device key across a lost introduction reply. The server
/// can then finish sign-in without issuing a second key or approval.
struct SyncIntroduction: Codable {
    let id: UUID
    let join: String
    let personKeyID: String
    let role: String?
    let device: SyncDeviceKey

    init(account: SyncAccount, device: SyncDeviceKey) throws {
        guard let kid = account.personKeyID, account.person != nil else { throw SyncFailure.changed }
        id = UUID()
        join = account.join
        personKeyID = kid
        role = account.role
        self.device = device
    }

    func matches(_ account: SyncAccount) -> Bool {
        account.join == join && account.personKeyID == personKeyID && account.person != nil && account.role == role
    }
}

enum SyncSignIn {
    // The account can be signed in for playback without being allowed to
    // enroll a key. Only offer renewal when the server says it can help.
    static func requireEnrollmentAccess(_ access: SyncJSON) throws {
        guard let manage = access["manage"] as? NSNumber, CFGetTypeID(manage) == CFBooleanGetTypeID(),
              let renew = access["sign_in_again"] as? NSNumber, CFGetTypeID(renew) == CFBooleanGetTypeID()
        else { throw SyncFailure.malformed }
        guard manage.boolValue else {
            throw renew.boolValue ? SyncFailure.sessionCannotManageKeys : SyncFailure.server(403)
        }
    }

    static func accountTime(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$"#, options: .regularExpression) != nil,
              ISO8601DateFormatter().date(from: String(value.prefix(19)) + "Z") != nil
        else { throw SyncFailure.identity }
        let precision = value.count > 20 ? String(value.dropFirst(20).dropLast()) : ""
        return String(value.prefix(19)) + "." + precision.padding(toLength: 6, withPad: "0", startingAt: 0) + "Z"
    }

    enum CapabilityError: Error { case passwordOnly }

    // The code itself can be redeemed with a different set of keys. A sealed
    // reply protects the returned credentials only after the code is sent.
    static func requireRedemptionTransport(_ proof: SyncAddress.Proof?) throws {
        guard proof == .validated || proof == .matched else { throw SyncFailure.codeTrust }
    }

    // Check the entire protocol before spending an app code or authorizing
    // a key replacement. A v1 enrollment cannot be retried with v2 keys.
    static func requireCapability(_ capability: SyncJSON, server: String, purpose: String) throws {
        guard capability["server_id"] as? String == server else { throw SyncFailure.identity }
        if ["disabled", "unsupported", "not_configured"].contains(capability.mergeText("state")) {
            throw CapabilityError.passwordOnly
        }
        let operation = purpose == "redeem" ? "app_codes" : purpose.replacingOccurrences(of: "-", with: "_")
        guard capability["state"] as? String == "available", capability["protocol"] as? String == "silo-sync-v2",
              let flag = capability[operation] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue,
              (capability["signature_suites"] as? [String])?.contains("ML-DSA-44-SHA256-KID") == true,
              (capability["sealed_reply_suites"] as? [String])?.contains("MLKEM768-HKDF-SHA256-AES256GCM") == true
        else { throw SyncFailure.unsupported }
    }

    static func signedBody(server: String, origin: String, purpose: String, timestamp: Int, challenge: Data,
                           reply: SyncKEMKey, person: SyncSigningKey?, device: SyncDeviceKey, code: String?,
                           approval: SyncPasskeyApproval.Signer? = nil) throws -> SyncJSON {
        guard ["sign-in", "introduce", "enroll", "redeem"].contains(purpose),
              (purpose == "redeem") == (code != nil) else { throw SyncFailure.malformed }
        let key = try device.point
        var payload: SyncJSON = ["purpose": purpose, "server_id": server, "iat": timestamp, "exp": timestamp + 120,
                                 "origin": origin, "reply_key": reply.publicKey.syncEncoded, "challenge": challenge.syncEncoded]
        if purpose != "sign-in" {
            payload["device_key"] = key.syncEncoded
            payload["device_name"] = SyncPlatform.name
            payload["device_platform"] = SyncPlatform.id
        }
        payload["code"] = code
        if let approval {
            guard approval.binding.server == server,
                  approval.binding.personKeyID == person?.commitment.syncHash.prefix(16).syncEncoded
            else { throw SyncFailure.identity }
            payload["passkey_approval"] = try approval.proof(purpose: purpose, device: key,
                                                            challenge: challenge, reply: reply.publicKey)
        }
        let content = try payload.syncData.syncEncoded
        let message = Data("silo-sync-v2.\(purpose).\(content)".utf8)
        var envelope: SyncJSON = ["payload": content]
        if let person, purpose != "sign-in" {
            envelope["kid"] = person.commitment.syncHash.prefix(16).syncEncoded
            envelope["sig"] = try person.sign(message).syncEncoded
            envelope["device_sig"] = try device.sign(message).syncEncoded
        } else {
            guard purpose == "sign-in" else { throw SyncFailure.identity }
            envelope["kid"] = key.syncHash.prefix(16).syncEncoded
            envelope["sig"] = try device.sign(message).syncEncoded
        }
        if let person, purpose == "redeem" || purpose == "enroll" {
            return ["message": envelope, "person_key": person.commitment.syncEncoded]
        }
        return envelope
    }

    @MainActor
    static func request(_ transport: SyncTransport, server: String, purpose: String,
                        person: SyncSigningKey?, device: SyncDeviceKey, code: String? = nil,
                        retryingIntroduction: Bool = false,
                        approval: () throws -> SyncPasskeyApproval.Signer? = { nil },
                        authorization: () async throws -> [String: String] = { [:] }) async throws -> SyncJSON {
        if purpose == "redeem" || code != nil { try requireRedemptionTransport(transport.proof) }
        let capability: SyncJSON
        do { capability = try await transport.request("GET", "/api/v2/auth/keys/capability") }
        catch SyncFailure.server(404) { throw CapabilityError.passwordOnly }
        try requireCapability(capability, server: server, purpose: purpose)
        let headers = try await authorization()
        let challenge = try await transport.request("POST", "/api/v2/auth/keys/challenge", body: [:])
        guard try challenge.syncString("server_id") == server else { throw SyncFailure.identity }
        let salt = try challenge.syncBytes("challenge", 32)
        let reply = try SyncKEMKey()
        try Task.checkCancellation()
        let supported = SyncPasskeyApproval.supported(capability) &&
            (transport.proof == .matched || transport.proof == .validated)
        let body = try signedBody(server: server, origin: transport.origin, purpose: purpose,
                                  timestamp: challenge.syncNumber("server_time"), challenge: salt,
                                  reply: reply, person: person, device: device, code: code,
                                  approval: supported ? approval() : nil)
        guard try body.syncData.count <= 32 * 1024 else { throw SyncFailure.tooLarge }
        let route = purpose == "redeem" ? "app-codes/redeem" : "keys/" + purpose
        let response: SyncJSON
        do {
            response = try await transport.request("POST", "/api/v2/auth/" + route, headers: headers, body: body)
        } catch SyncFailure.server(409) where purpose == "introduce" && retryingIntroduction {
            // Conflict may mean the first request reached the server. Only
            // the staged device can prove possession on a fresh challenge.
            do {
                return try await request(transport, server: server, purpose: "sign-in",
                                         person: person, device: device, approval: approval)
            } catch SyncFailure.signatureInvalid {
                // A pending-key limit can also return conflict. It says
                // nothing about the person key used by the introduction.
                throw SyncFailure.server(409)
            }
        }
        let sealed = try response.syncBytes("epk", SyncKEMKey.ciphertextLength) +
            response.syncBytes("nonce", 12) + response.syncBytes("ciphertext")
        return try SyncCrypto.unseal(sealed, with: reply, salt: salt).syncObject
    }

    static func credentials(_ reply: SyncJSON, server: String, url: String, name: String?) throws
        -> ReceiverPairingCoordinator.PersistedPairing {
        guard reply["status"] as? String == "signed_in", let tokens = reply["tokens"] as? SyncJSON,
              let user = tokens["user"] as? SyncJSON, let id = user["id"] as? String,
              try reply.syncString("account_id") == id else { throw SyncFailure.identity }
        return try .init(url: url, fetchedName: name, verifiedServerId: server, accessToken: tokens.syncString("access_token"),
                         refreshToken: tokens.syncString("refresh_token"), accountID: id, username: user.syncString("username"))
    }
}

// Local only. A server acceptance can outlive the write to AccountStore.
// Keep the device key separate from active keys until that exact login is durable.
struct SyncEnrollment: Codable {
    let patch: Data
    let device: SyncDeviceKey
    let deviceID: String
    let record: Data?
    let serverID: String
    let slot: String?
    let epoch: UUID?
    let credentialCommit: Data
    let installed: Bool
    let forgetPrior: Bool
    var reusesLogin: Bool?
}

extension SyncStore {
    var accounts: [SyncAccount] { (try? SyncAccount.all(servers)) ?? [] }

    @discardableResult
    func newSession(link: SyncJoin? = nil, codeSource: ServerCodeSource? = nil,
                    local: Account? = nil, synced selectionAccount: SyncAccount? = nil,
                    pin: String = "", replacePersonKey: Bool = false,
                    codeSaved: ((ServerCodeReceipt) -> Void)? = nil) async throws -> String? {
        let selection = TokenStore.shared.selectionRevision
        markActivation("E01")
        try await refreshIfAvailable()
        guard var state = vault else { throw SyncFailure.storage }
        var transport: SyncTransport
        let server: String
        let endpoint: SyncAddress
        let held: Data?
        let synced: SyncAccount?
        if let selected = selectionAccount {
            guard let current = accounts.first(where: { $0.id == selected.id }),
                  current.join == selected.join, current.person == selected.person,
                  state.unverified?[current.id] != current.join else { throw SyncFailure.changed }
            synced = current
            if let local {
                // A direct login may have been used to approve this pending
                // device. Only resume that exact login and device key.
                guard let epoch = local.epoch, state.sessionEpochs?[current.id] == epoch,
                      local.tvOwner == nil, local.serverUserId == current.account, current.contains(local.origin),
                      state.restoration?[current.id]?.join == current.join,
                      state.restoration?[current.id]?.status == .approval,
                      state.keys[current.id] != nil else { throw SyncFailure.changed }
            }
            server = current.server
            held = current.pin
            transport = try await current.connect(key: state.keys[current.id] == nil, preferred: local?.origin,
                                                  credentialOrigin: local?.origin)
            guard let route = current.routes?.first(where: { $0.url == transport.base }) else { throw SyncFailure.identity }
            endpoint = route
        } else {
            synced = nil
            let url: String
            if let link { url = link.address }
            else if let local { url = try SyncWireAddress.typed(local.origin) }
            else { throw SyncFailure.malformed }
            let known = accounts.first { $0.contains(url) }
            // Retain the previous TLS pin only for a matching personal login
            // at its saved address. A join link must prove its own identity.
            let previous = state.previousLogins?.first { prior in
                guard known == nil, link == nil, let local, local.tvOwner == nil,
                      local.serverUserId == prior.account, Self.matchServer(local) == prior.server else { return false }
                return prior.routes.contains { $0.url == url }
            }
            let saved = (known?.routes ?? previous?.routes)?.first(where: { $0.url == url })
            endpoint = SyncAddress.enrollmentRoute(url: url, hasLink: link != nil, localEpoch: local?.epoch,
                                                   saved: saved, sessionEpochs: state.sessionEpochs)
            (transport, server) = try await endpoint.connect(pin: known?.pin ?? previous?.pin, key: true)
            if let known, known.server != server { throw SyncFailure.identity }
            if let previous, previous.server != server { throw SyncFailure.identity }
            held = accounts.first { $0.server == server }?.pin ?? previous?.pin
            if known == nil, let held, held != previous?.pin {
                let checked = try await endpoint.connect(pin: held, key: true)
                guard checked.1 == server else { throw SyncFailure.identity }
                transport = checked.0
            }
        }
        markActivation("E02")
        let address = transport.base
        let registry = ServerRegistry.shared.entry(matching: ServerRegistry.serverId(for: local?.origin ?? address))
        if let known = registry?.verifiedServerId, known != server { throw SyncFailure.identity }
        if let expected = codeSource?.server, server != expected { throw SyncFailure.codeServerMismatch }
        let existing = synced ?? accounts.first { $0.server == server && $0.account == local?.serverUserId }
        let reset = existing.map { state.unverified?[$0.id] == $0.join } ?? false
        let scopeID = local.flatMap { $0.serverUserId }.map { server + "/" + $0 }
        let previous = scopeID.flatMap { state.replacements?[$0] }
        let recovering = previous != nil && previous?.review.epoch == local?.epoch && previous?.review.join == existing?.join
        let needsReview = existing.map { local != nil && state.keyChecks?[$0.id] == $0.join } ?? false
        let ownKey = reset || replacePersonKey || recovering || needsReview ? nil : existing.flatMap { state.keys[$0.id] }
        let retry = synced.flatMap { account -> SyncIntroduction? in
            guard let prior = state.pendingIntroductions?[account.id], prior.matches(account) else { return nil }
            return prior
        }
        let device = try ownKey ?? retry?.device ?? SyncDeviceKey()
        let seed = recovering ? previous?.key : ((reset || replacePersonKey) ? nil : existing?.person)
        let person = try seed.map { try SyncSigningKey(seed: $0) } ?? SyncSigningKey()
        let personID = person.commitment.syncHash.prefix(16).syncEncoded
        if replacePersonKey && local == nil { throw SyncFailure.changed }
        var enrollment: Account?
        let purpose: String
        if let local {
            guard local.isSignedIn, local.serverUserId != nil,
                  registry?.id == local.serverId, local.origin == registry?.url else { throw SyncFailure.identity }
            guard synced == nil || ownKey != nil else { throw SyncFailure.changed }
            purpose = ownKey == nil ? "enroll" : "sign-in"
        } else if link != nil {
            purpose = "redeem"
        } else {
            guard existing?.person != nil || ownKey != nil else { throw SyncFailure.unavailable }
            purpose = ownKey == nil ? "introduce" : "sign-in"
        }
        if purpose == "introduce", let synced, retry == nil {
            state = try enrollmentState(state, scope: synced.id)
            if state.pendingIntroductions == nil { state.pendingIntroductions = [:] }
            state.pendingIntroductions?[synced.id] = try SyncIntroduction(account: synced, device: device)
            try save(state)
        }
        func discardAttempt() throws {
            guard purpose == "introduce", let synced, let id = state.pendingIntroductions?[synced.id]?.id,
                  var current = vault, current.pendingIntroductions?[synced.id]?.id == id else { return }
            current.pendingIntroductions?[synced.id] = nil
            try save(current)
        }
        let reply: SyncJSON
        do {
            markActivation("E04")
            reply = try await SyncSignIn.request(transport, server: server, purpose: purpose, person: person,
                                                 device: device, code: link?.code, retryingIntroduction: retry != nil,
                                                 approval: {
                guard let synced, synced.role == "admin" else { return nil }
                let current = try enrollmentState(state, scope: synced.id)
                try rememberApprovalSupport(synced, in: current)
                return try passkeyApproval?.signer(for: synced, in: current)
            }) {
                guard let local, purpose == "enroll" else { return [:] }
                guard transport.proof == .matched || transport.proof == .validated else { throw SyncFailure.identity }
                markActivation("E03")
                let current = try await Self.enrollmentAccount(local)
                guard let token = current.accessToken else { throw SyncFailure.renewSignIn }
                let access = try await transport.request("GET", "/api/v2/auth/keys/session",
                                                         headers: ["Authorization": "Bearer " + token])
                try SyncSignIn.requireEnrollmentAccess(access)
                let auth = await Self.sessionHeaders(current, token: token)
                guard let main = try await mainProfileHeaders(server: transport, session: auth, pin: pin)
                else { throw SyncFailure.profilePINRequired }
                guard let epoch = current.epoch, let scopeID else { throw SyncFailure.changed }
                let listing = try await readCheckedKeys(existing, server: transport, headers: main)
                let held = try (listing["person_key"] as? SyncJSON)?.syncString("kid")
                if let held, held != personID {
                    let review = SyncReplacement.Review(scope: scopeID, epoch: epoch, join: existing?.join, serverKey: held)
                    let confirmed = replacePersonKey ? keyReview : nil
                    keyReview = review
                    guard try SyncReplacement.decision(held, proposed: personID, scope: scopeID, epoch: epoch,
                                                       join: existing?.join, confirmed: confirmed) == review
                    else { throw SyncFailure.changed }
                    // A changed list or login expires confirmation, even if
                    // the user is still looking at the same account label.
                    try await refresh(force: true)
                    guard try AccountStore.shared.account(current.localAccountId, onServer: current.serverId)?.epoch == epoch
                    else { throw SyncFailure.changed }
                    state = try enrollmentState(state, scope: scopeID)
                    if state.replacements == nil { state.replacements = [:] }
                    state.replacements?[scopeID] = SyncReplacement(review: review, key: person.seed)
                    try save(state)
                    let checked = try await readCheckedKeys(existing, server: transport, headers: main)
                    guard checked.mergeMap("person_key").mergeText("kid") == held else { throw SyncFailure.changed }
                    let result = try await transport.request("PUT", "/api/v2/auth/keys/person", headers: main,
                        body: ["person_key": person.commitment.syncEncoded])
                    guard try result.syncString("person_key_id") == personID else { throw SyncFailure.identity }
                } else if replacePersonKey && !recovering {
                    throw SyncFailure.changed
                }
                keyReview = nil
                enrollment = current
                markActivation("E04")
                return main
            }
        } catch SyncSignIn.CapabilityError.passwordOnly {
            if link != nil { throw SyncFailure.codeUnavailable }
            try discardAttempt()
            guard let local, synced == nil else { throw SyncFailure.renewSignIn }
            try await savePasswordLogin(local, transport: transport, server: server, existing: existing,
                                        name: registry?.fetchedName ?? transport.origin)
            markActivation(nil)
            return nil
        } catch SyncFailure.approvalDenied {
            try discardAttempt()
            // Keep an administrator's next explicit request independent of
            // the denied or expired introduction.
            if let existing, var latest = try? enrollmentState(state, scope: existing.id),
               latest.sessionEpochs?[existing.id] == nil {
                latest.keys[existing.id] = nil
                try save(latest)
            }
            throw SyncFailure.approvalDenied
        } catch SyncFailure.signatureInvalid {
            try discardAttempt()
            if let existing, purpose == "sign-in" || purpose == "introduce" {
                try await rejectKey(existing)
            }
            throw SyncFailure.renewSignIn
        } catch let failure as SyncFailure {
            switch failure {
            case .providerDenied, .providerRenewal, .renewSignIn, .unsupported, .identity,
                 .server(400), .server(401), .server(403), .server(422):
                try discardAttempt()
            default: break
            }
            throw failure
        }
        markActivation("E05")
        let account = try reply.syncString("account_id")
        let scope = "\(server)/\(account)"
        guard local == nil || local?.serverUserId == account, synced == nil || synced?.account == account
        else { throw SyncFailure.identity }
        if reply["status"] as? String == "approval_required", existing != nil {
            var latest = try enrollmentState(state, scope: scope)
            latest.keys[scope] = device
            latest.pendingIntroductions?[scope] = nil
            try save(latest)
            throw SyncFailure.approvalRequired
        }
        guard let proof = transport.proof, reply["status"] as? String == "signed_in" else { throw SyncFailure.identity }
        let accepted = try SyncConnection.signedPin(reply, held: held, address: endpoint, proof: proof)
        if proof == .plain, held == nil, let accepted {
            let upgraded = try await endpoint.connect(pin: accepted, key: true)
            guard upgraded.1 == server else { throw SyncFailure.identity }
            transport = upgraded.0
        }
        let prior = accounts.first { $0.id == scope }
        // Registry IDs retain the original spelling even when the wire
        // address lowercases a host or removes its default port.
        let registeredURL = try local?.origin ?? AccountStore.shared.accounts().first { saved in
            guard saved.tvOwner == nil, saved.serverUserId == account, prior?.contains(saved.origin) == true,
                  let epoch = saved.epoch, epoch == state.sessionEpochs?[scope] else { return false }
            // Reuse an alternate address for redemption only when the saved
            // login was already verified against this deployment.
            return link == nil || Self.matchServer(saved) == server
        }?.origin ?? address
        let credentials = try SyncSignIn.credentials(reply, server: server, url: registeredURL,
                                                     name: registry?.fetchedName ?? existing?.name)
        let tokens = reply["tokens"] as? SyncJSON
        let user = tokens?["user"] as? SyncJSON
        let created = try SyncSignIn.accountTime(tokens?["account_created_at"] as? String)
        let unverified = prior.map { state.unverified?[$0.id] == $0.join } ?? false
        var replace = false
        let uncertain = unverified || (purpose == "redeem" && prior?.created != nil && created != nil && prior?.created != created)
        if let prior, uncertain {
            guard local != nil || link != nil else { throw SyncFailure.changed }
            do {
                replace = try await reviewLogin(prior, created: created, username: credentials.username ?? account, unverified: true)
            } catch {
                _ = try? await transport.request("POST", "/api/v2/auth/logout",
                                                 headers: ["Authorization": "Bearer " + credentials.accessToken])
                throw error
            }
        }
        markActivation("E06")
        let installed = reply["person_key_id"] as? String == personID
        if uncertain && !installed { throw SyncFailure.identity }
        let replacement = (purpose == "redeem" || purpose == "enroll") && installed && prior?.person != nil &&
            prior?.person != person.seed
        // A live device key remains usable when another device has
        // changed the person key. Never install an unconfirmed seed.
        if !installed && purpose == "enroll" { throw SyncFailure.identity }

        // The list edit contains only the confirmed person key and public device ID.
        let now = SyncPlatform.now
        let kid = try device.point.syncHash.prefix(16).syncEncoded
        var fields: SyncJSON = ["account_id": account, "name": credentials.username ?? account]
        fields["role"] = user?["role"] as? String
        fields["account_created_at"] = replace ? created : prior?.created ?? created
        if installed {
            fields["person_key"] = person.seed.syncEncoded
            fields["person_public_key"] = person.commitment.syncEncoded
        }
        var patch: SyncJSON = ["server_id": server, "address": address, "name": credentials.fetchedName ?? transport.origin,
                               "fields": fields, "kid": kid, "at": now]
        patch["prior"] = prior?.join
        if let confirmed = state.replacements?[scope], installed, confirmed.key == person.seed {
            patch["retired"] = confirmed.review.serverKey
        }
        if let prior, uncertain || replacement {
            patch["reviewed"] = try JSONEncoder().encode(prior).syncEncoded
            patch["replace"] = replace
        }
        patch["tls_pin"] = accepted?.syncEncoded
        patch["reached"] = endpoint.reached
        patch["matched"] = transport.proof == .matched || proof == .first(accepted ?? Data())
        markActivation("E07")
        try await SyncConnection.refresh(transport, server: server, token: credentials.accessToken,
                                         held: held, address: endpoint, patch: &patch)
        // A sign-in using an existing local device key keeps the current login.
        let expectedToken = local != nil && enrollment == nil ? local?.refreshToken : credentials.refreshToken
        guard let expectedToken, !expectedToken.isEmpty else { throw SyncFailure.changed }
        let acceptedLogin = try SyncEnrollment(
            patch: patch.syncData, device: device, deviceID: state.id, record: state.remote?.record,
            serverID: local?.serverId ?? ServerRegistry.serverId(for: registeredURL),
            slot: local?.localAccountId, epoch: local?.epoch,
            credentialCommit: Data(expectedToken.utf8).syncHash, installed: installed, forgetPrior: uncertain,
            reusesLogin: local != nil && enrollment == nil)
        let staged = try stageEnrollment(acceptedLogin, scope: scope, snapshot: state)
        try await Account.$installingEnrollment.withValue(acceptedLogin.credentialCommit) {
            if let local = enrollment {
                // Enrollment opens a device session. Rotate this account in
                // place without switching the active server or profile.
                markActivation("E08")
                let tokens = TokenStore.shared
                let rotated: Bool
                if let expected = await tokens.refreshAccountIdentity(),
                   expected.serverId == local.serverId, expected.localAccountId == local.localAccountId,
                   let captured = await tokens.captureRefreshCredential(expected: expected),
                   captured.refreshToken == local.refreshToken, case .persistentServer = captured.owner {
                    rotated = await tokens.saveRefreshedTokens(credentials.accessToken, credentials.refreshToken,
                                                              replacing: captured)
                } else {
                    rotated = await tokens.saveInactiveServerRefresh(accessToken: credentials.accessToken,
                                                                    refreshToken: credentials.refreshToken,
                                                                    replacing: local, for: local.serverId)
                }
                guard rotated else { throw SyncFailure.changed }
                AccountDirectory.shared.reload()
            } else if local == nil {
                let registry = ServerRegistry.shared
                let id = ServerRegistry.serverId(for: credentials.url)
                let saved = registry.entry(matching: id)
                guard saved?.verifiedServerId == nil || saved?.verifiedServerId == server else { throw SyncFailure.identity }
                let route = ServerEntry(id: saved?.id ?? id, url: saved?.url ?? credentials.url,
                                        fetchedName: saved?.fetchedName ?? credentials.fetchedName,
                                        lastUsedAt: saved?.lastUsedAt ?? Date(), verifiedServerId: server)
                guard registry.addOrUpdate(route, deferMerging: true) != nil else { throw SyncFailure.storage }
                let committed: Account
                do {
                    committed = try await TokenStore.shared.saveSyncSession(serverID: route.id, origin: route.url,
                        accessToken: credentials.accessToken, refreshToken: credentials.refreshToken,
                        accountID: credentials.accountID, username: credentials.username, expectedRevision: selection,
                        allowRefreshingLogin: synced == nil)
                } catch AccountStoreError.credentialsChanged { throw SyncFailure.changed }
                catch { throw SyncFailure.storage }
                AccountDirectory.shared.reload()
                if let link, let codeSaved {
                    // Capture the actual keychain commit before any fallible Sync work.
                    let receipt = try ServerCodeReceipt(committed, server: server, user: account, address: link.address,
                                                        name: route.fetchedName, verified: Self.matchServer)
                    codeSaved(receipt)
                }
            }
        }
        guard try promoteEnrollment(staged, scope: scope, saved: AccountStore.shared.accounts()) else {
            throw SyncFailure.changed
        }
        markActivation("E09")
        try await flushPending(only: scope)
        markActivation(nil)
        return scope
    }

    // Refresh can save key checks while the sign-in awaits the server.
    // Check the selected account against the snapshot, then change only that account.
    private func enrollmentState(_ snapshot: SyncVault, scope: String) throws -> SyncVault {
        guard let latest = vault, latest.uncertainDelete == nil, latest.id == snapshot.id,
              latest.remote?.record == snapshot.remote?.record,
              latest.listBytes == snapshot.listBytes, latest.pending[scope] == snapshot.pending[scope],
              latest.pendingIntroductions?[scope]?.id == snapshot.pendingIntroductions?[scope]?.id,
              latest.sessionEpochs?[scope] == snapshot.sessionEpochs?[scope],
              latest.unverified?[scope] == snapshot.unverified?[scope] else { throw SyncFailure.changed }
        return latest
    }

    func stageEnrollment(_ work: SyncEnrollment, scope: String, snapshot: SyncVault) throws -> Data {
        var latest = try enrollmentState(snapshot, scope: scope)
        let staged = try JSONEncoder().encode(work)
        latest.pending[scope] = staged
        try save(latest)
        return staged
    }

    // An older login on the same slot is insufficient. The receipt survives
    // refresh, while stages from older builds can still match the exact token.
    func promoteEnrollment(_ staged: Data, scope: String, saved: [Account]) throws -> Bool {
        let work = try JSONDecoder().decode(SyncEnrollment.self, from: staged)
        let patch = try work.patch.syncObject
        let account = try patch.mergeMap("fields").syncString("account_id")
        let server = try patch.syncString("server_id")
        let prior = accounts.first { $0.id == scope }
        guard var latest = vault, latest.pending[scope] == staged, latest.id == work.deviceID,
              latest.remote?.record == work.record, scope == server + "/" + account,
              prior?.join == patch["prior"] as? String else { throw SyncFailure.changed }
        guard let registered = saved.first(where: { row in
            guard row.isSignedIn, row.serverUserId == account,
                  ServerRegistry.serverIdsMatch(row.serverId, work.serverID),
                  work.slot == nil || row.localAccountId == work.slot,
                  work.epoch == nil || row.epoch == work.epoch,
                  let token = row.refreshToken else { return false }
            if work.reusesLogin == true, work.slot != nil, work.epoch != nil { return true }
            return row.enrollmentReceipt == work.credentialCommit || Data(token.utf8).syncHash == work.credentialCommit
        }), let epoch = registered.epoch else { return false }
        // Validate against the current list before changing local ownership.
        var checked = try latest.list
        try Self.applyAccount(patch, list: &checked, device: latest.id)
        if work.forgetPrior, let prior { latest.forgetHoldings(prior) }
        latest.keys[scope] = work.device
        latest.pendingIntroductions?[scope] = nil
        if work.installed { latest.keyChecks?[scope] = nil }
        else { latest.requireKeyCheck(scope, join: prior?.join ?? patch.mergeText("at")) }
        latest.pending[scope] = work.patch
        if latest.sessionEpochs == nil { latest.sessionEpochs = [:] }
        latest.sessionEpochs?[scope] = epoch
        try save(latest, requiring: registered)
        return true
    }

    func rejectKey(_ account: SyncAccount) async throws {
        do { try await refresh(force: true, settle: false) }
        catch where Self.storeUnavailable(error) { try Task.checkCancellation() }
        guard var state = vault, accounts.contains(where: {
            $0.id == account.id && $0.join == account.join && $0.person == account.person
        }) else { throw SyncFailure.changed }
        if state.unverified == nil { state.unverified = [:] }
        state.unverified?[account.id] = account.join
        let members = accounts.filter { $0.server == account.server }
        if members.filter({ state.keys[$0.id] != nil || $0.person != nil }).allSatisfy({ state.unverified?[$0.id] == $0.join }) {
            for member in members { state.unverified?[member.id] = member.join }
        }
        try save(state)
    }

    // The sheet can outlive a token refresh. Use the same saved login for
    // both the enrollment request and the subsequent credential replacement.
    static func enrollmentAccount(_ selected: Account, accounts: AccountStore = .shared,
                                  http: HTTPClient = .shared) async throws -> Account {
        func current() throws -> Account {
            guard let row = try accounts.account(selected.localAccountId, onServer: selected.serverId),
                  row.isSignedIn, row.epoch == selected.epoch, row.origin == selected.origin,
                  row.serverUserId == selected.serverUserId else { throw SyncFailure.changed }
            return row
        }
        let saved = try current()
        guard saved.refreshToken?.isEmpty == false else { throw SyncFailure.renewSignIn }
        let bearer = await http.freshAccessToken(serverId: saved.serverId, localAccountId: saved.localAccountId)
        switch bearer {
        case .token(let token):
            let refreshed = try current()
            guard refreshed.accessToken == token else { throw SyncFailure.changed }
            return refreshed
        case .rejected: throw SyncFailure.renewSignIn
        case .providerUnavailable: throw SyncFailure.providerUnavailable
        case .unreachable: throw SyncFailure.unavailable
        }
    }

    static func sessionHeaders(_ local: Account, token: String) async -> [String: String] {
        var headers = ["Authorization": "Bearer " + token]
        if await TokenStore.shared.getActiveServerId() == local.serverId,
           await TokenStore.shared.getAccessToken() == token {
            headers["X-Profile-Id"] = await TokenStore.shared.getProfileId()
            headers["X-Profile-Token"] = await TokenStore.shared.getProfileToken()
        }
        return headers
    }

    // An earlier build could save an accepted sign-in link before it
    // noticed the old list key. Recover that patch only when the server
    // still holds this exact replacement and the original join is current.
    static func verifiedReplacement(_ patch: SyncJSON, prior: SyncAccount, held: String?) throws -> SyncJSON {
        let fields = patch.mergeMap("fields")
        guard patch.mergeText("server_id") == prior.server, fields.mergeText("account_id") == prior.account,
              patch.mergeText("prior") == prior.join, fields["account_created_at"] as? String == prior.created,
              let held else { throw SyncFailure.changed }
        let commitment = try SyncSigningKey(seed: fields.syncBytes("person_key", 32)).commitment
        guard try fields.syncBytes("person_public_key", 32) == commitment,
              held == commitment.syncHash.prefix(16).syncEncoded else { throw SyncFailure.changed }
        var repaired = patch
        repaired["reviewed"] = try JSONEncoder().encode(prior).syncEncoded
        repaired["replace"] = false
        return repaired
    }

    private func pendingPatch(_ bytes: Data, scope: String) async throws -> SyncJSON {
        let patch = try bytes.syncObject
        guard patch["reviewed"] == nil, let key = patch.mergeMap("fields")["person_key"] as? String,
              let prior = accounts.first(where: { $0.id == scope }),
              let old = prior.person, old.syncEncoded != key else { return patch }
        guard prior.join == patch.mergeText("prior"), var state = vault else { throw SyncFailure.changed }
        state.requireKeyCheck(scope, join: prior.join)
        try save(state)
        let (server, auth) = try await removalSession(prior)
        let listed = try await readCheckedKeys(prior, server: server, headers: auth)
        return try Self.verifiedReplacement(patch, prior: prior, held: listed.mergeMap("person_key")["kid"] as? String)
    }

    func flushPending(only target: String? = nil,
                      savedAccounts: () throws -> [Account] = { try AccountStore.shared.accounts() }) async throws {
        guard let pending = vault?.pending else { return }
        var failure: Error?
        for (scope, original) in pending where target == nil || target == scope {
            try Task.checkCancellation()
            guard vault?.pending[scope] == original else { continue }
            do {
                let bytes: Data
                if try original.syncObject["credentialCommit"] != nil {
                    guard try promoteEnrollment(original, scope: scope, saved: savedAccounts()),
                          let promoted = vault?.pending[scope] else { continue }
                    bytes = promoted
                } else { bytes = original }
                let patch = try await pendingPatch(bytes, scope: scope)
                try await edit(offline: true) { list, state in
                    guard state.pending[scope] == bytes else { throw SyncFailure.changed }
                    try Self.applyAccount(patch, list: &list, device: state.id)
                    return [:]
                }
                guard var state = vault else { throw SyncFailure.storage }
                if state.pending[scope] == bytes {
                    state.pending[scope] = nil
                    state.replacements?[scope] = nil
                    state.unverified?[scope] = nil
                    try save(state)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    private func savePasswordLogin(_ local: Account, transport: SyncTransport, server: String,
                                   existing: SyncAccount?, name: String) async throws {
        guard transport.proof == .matched || transport.proof == .validated,
              let id = local.serverUserId else { throw SyncFailure.identity }
        let current = try await Self.enrollmentAccount(local)
        guard let bearer = current.accessToken else { throw SyncFailure.renewSignIn }
        let me = try await transport.request("GET", "/api/v2/account/me", headers: ["Authorization": "Bearer " + bearer])
        guard try me.syncString("id") == id else { throw SyncFailure.identity }
        let created = try SyncSignIn.accountTime(me["account_created_at"] as? String)
        let now = SyncPlatform.now
        var fields: SyncJSON = ["account_id": id, "name": me["username"] as? String ?? current.username ?? id]
        fields["role"] = me["role"] as? String
        fields["account_created_at"] = existing?.created ?? created
        var patch: SyncJSON = ["server_id": server, "address": transport.base, "name": name,
                               "at": now, "password": true, "fields": fields]
        patch["prior"] = existing?.join
        if let existing, vault?.unverified?[existing.id] == existing.join {
            let replace = try await reviewLogin(existing, created: created, username: fields.mergeText("name"), unverified: true)
            patch["reviewed"] = try JSONEncoder().encode(existing).syncEncoded
            patch["replace"] = replace
            if replace { fields["account_created_at"] = created; patch["fields"] = fields }
        }
        try await SyncConnection.refresh(transport, server: server, token: bearer, held: existing?.pin,
                                         address: SyncAddress(transport.base, reached: true), patch: &patch)
        guard var state = vault else { throw SyncFailure.changed }
        let scope = server + "/" + id
        state.pending[scope] = try patch.syncData
        if state.sessionEpochs == nil { state.sessionEpochs = [:] }
        state.sessionEpochs?[scope] = current.epoch
        state.keys[scope] = nil
        try save(state, requiring: current)
        try await flushPending(only: scope)
    }

    static func applyAccount(_ patch: SyncJSON, list: inout SyncJSON, device: String) throws {
        guard let fields = patch["fields"] as? SyncJSON else { throw SyncFailure.malformed }
        let serverID = try patch.syncString("server_id")
        let accountID = try fields.syncString("account_id")
        let now = try patch.syncString("at")
        let password = patch["password"] as? Bool == true
        let kid = try password ? "" : patch.syncString("kid")
        let removed = list["removed"] as? SyncJSON
        for (kind, id) in [("servers", serverID), ("accounts", serverID + "/" + accountID)] {
            if let mark = (removed?[kind] as? [SyncJSON])?.first(where: { $0["id"] as? String == id }),
               try mark.syncString("at") >= now { throw SyncFailure.changed }
        }
        if let reviewed = patch["reviewed"] as? String {
            let prior = try JSONDecoder().decode(SyncAccount.self, from: Data(syncEncoded: reviewed))
            guard prior.server == serverID, prior.account == accountID,
                  let current = try SyncAccount.all(list.syncObjects("servers")).first(where: { $0.id == prior.id }),
                  current.id == prior.id else { throw SyncFailure.changed }
            let expected = patch["replace"] as? Bool == true ? now : prior.join
            if current.join == expected, current.person?.syncEncoded == fields["person_key"] as? String,
               current.created == fields["account_created_at"] as? String,
               try password || list.syncObjects("devices").contains(where: { deviceRow in
                   deviceRow["id"] as? String == device && (deviceRow["keys"] as? [SyncJSON] ?? []).contains {
                       $0["kid"] as? String == kid && $0["server_id"] as? String == serverID && $0["account_id"] as? String == accountID
                   }
               }) { return }
            guard current.join == prior.join, current.person == prior.person, current.created == prior.created
            else { throw SyncFailure.changed }
            if patch["replace"] as? Bool == true { try replaceMembership(prior, in: &list, at: now) }
            else { try refreshMembership(prior, in: &list, at: now) }
        }
        var servers = try list.syncObjects("servers")
        let i = servers.firstIndex { $0["server_id"] as? String == serverID } ?? servers.count
        if i == servers.count {
            servers.append(["server_id": serverID, "name": try patch.syncString("name"), "added_at": now,
                            "sign_in": "key", "addresses": [SyncJSON](), "accounts": [SyncJSON]()])
        }
        var accounts = try servers[i].syncObjects("accounts")
        let j = accounts.firstIndex { $0["account_id"] as? String == accountID } ?? accounts.count
        if j == accounts.count {
            guard patch["prior"] == nil else { throw SyncFailure.changed }
            var newMember: SyncJSON = ["added_at": now, "server_joined_at": servers[i]["added_at"] as? String ?? SyncMerge.earliest]
            let marks = removed?.mergeRows("accounts") ?? []
            newMember["retired_person_key_ids"] = marks.first { $0.mergeText("id") == serverID + "/" + accountID }?["person_key_ids"]
            accounts.append(newMember)
        } else {
            let joined = accounts[j]["added_at"] as? String ?? SyncMerge.earliest
            guard joined == patch["prior"] as? String || joined == now else { throw SyncFailure.changed }
            if let previous = accounts[j]["person_key"] as? String, let next = fields["person_key"] as? String,
               previous != next { throw SyncFailure.changed }
        }
        if let retired = patch["retired"] as? String {
            var ids = Set(accounts[j].mergeStrings("retired_person_key_ids"))
            ids.insert(retired)
            accounts[j]["retired_person_key_ids"] = ids.sorted()
        }
        if fields["person_public_key"] != nil {
            let id = try fields.syncBytes("person_public_key", 32).syncHash.prefix(16).syncEncoded
            guard !accounts[j].mergeStrings("retired_person_key_ids").contains(id) else { throw SyncFailure.changed }
        }
        let mode = password ? "password" : "key"
        if servers[i].mergeText("sign_in") != mode {
            var changes = servers[i].mergeMap("changed")
            changes["sign_in"] = try SyncConnection.after(now, changes["sign_in"] as? String)
            servers[i]["sign_in"] = mode
            servers[i]["changed"] = changes
        }
        if password {
            for index in accounts.indices where accounts[index]["person_key"] != nil {
                var changes = accounts[index].mergeMap("changed")
                changes["person_key"] = try SyncConnection.after(now, changes["person_key"] as? String)
                accounts[index]["changed"] = changes
                accounts[index]["person_key"] = nil
                accounts[index]["person_public_key"] = nil
            }
        }
        var stamps = accounts[j]["changed"] as? [String: String] ?? [:]
        for key in ["name", "role", "person_key", "person_public_key"] where fields[key] != nil {
            if accounts[j][key] as? String != fields[key] as? String {
                stamps[key] = try SyncConnection.after(now, stamps[key])
            }
        }
        accounts[j]["changed"] = stamps
        accounts[j].merge(fields) { _, new in new }
        servers[i]["accounts"] = accounts
        try SyncConnection.apply(patch, to: &servers[i])
        list["servers"] = servers
        if password { return }
        var devices = try list.syncObjects("devices")
        let d = devices.firstIndex { $0["id"] as? String == device } ?? devices.count
        if d == devices.count {
            devices.append(["id": device, "name": SyncPlatform.name, "platform": SyncPlatform.id,
                            "kind": SyncPlatform.personalDeviceKind, "added_at": now])
        }
        var keys = devices[d]["keys"] as? [SyncJSON] ?? []
        if let prior = keys.firstIndex(where: {
            $0["server_id"] as? String == serverID && $0["account_id"] as? String == accountID
        }) {
            if keys[prior]["kid"] as? String == kid { return }
            var history = devices[d]["past_keys"] as? [SyncJSON] ?? []
            history.append(keys.remove(at: prior))
            devices[d]["past_keys"] = history
        }
        keys.append(["server_id": serverID, "account_id": accountID, "kid": kid, "added_at": now])
        devices[d]["keys"] = keys
        list["devices"] = devices
    }

}
#endif
