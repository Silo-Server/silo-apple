#if !os(tvOS)
import Foundation

struct SyncTVApproval: Identifiable {
    let id = UUID()
    let name: String
    let tvID: String
    let platform: String
    let account: String
    let code: String
}

extension SyncStore {
    /// All selected accounts share one pairing ID, one reader and the same
    /// transport. A result belongs only to the push whose address it echoes.
    func setupTV(link: String, accounts choices: [SyncAccount],
                 confirm: (SyncTVApproval) async -> Bool,
                 result: (SyncAccount, Bool) -> Void) async throws -> Bool {
        guard !choices.isEmpty, Set(choices.map(\.id)).count == choices.count else { throw SyncFailure.malformed }
        try await refreshIfAvailable()
        let relay = try SyncRelay(scanned: link)
        let hello = try await relay.select("tv")
        let owner = try SyncLANOwner(tvID: hello.syncString("tvDeviceId"), name: hello.syncString("tvName"),
                                     platform: hello.syncString("tvPlatform"))
        guard let state = hello["state"] as? String, state == "setup" || (state == "login" && choices.count == 1)
        else { throw SyncFailure.changed }
        var successes = 0
        do {
            for account in choices {
                try Task.checkCancellation()
                guard let current = verifiedAccounts.first(where: { $0.id == account.id && $0.join == account.join }) else {
                    result(account, false)
                    continue
                }
                let server: SyncTransport
                let headers: [String: String]
                do {
                    (server, headers) = try await removalSession(current)
                } catch {
                    try Task.checkCancellation()
                    result(account, false)
                    continue
                }
                var push: SyncJSON = ["serverURL": server.base, "serverName": current.name,
                    "serverIdentity": current.server, "accountId": current.account, "joinId": current.join,
                    "accountName": current.username, "endpoints": current.tvEndpoints]
                push["storeURL"] = vault?.remote?.store
                try await relay.send("pushServer", push)
                let started = try await relay.next()
                guard started["serverURL"] as? String == server.base else { throw SyncFailure.identity }
                if started["type"] as? String == "serverResult", started["status"] as? String == "failed" {
                    result(account, false)
                    continue
                }
                guard started["type"] as? String == "deviceStarted" else { throw SyncFailure.malformed }
                let binding = try started.syncBytes("binding", 32)
                let code = try started.syncString("userCode")
                guard DeviceUserCode.isComplete(code) else { throw SyncFailure.malformed }
                let lookup = try await server.request("GET", "/api/v2/auth/device?code=" + DeviceUserCode.normalized(code), headers: headers)
                guard try lookup.syncBytes("binding", 32) == binding, lookup["status"] as? String == "pending",
                      lookup["temporary"] as? Bool != true, try lookup.syncString("match_code") == started.syncString("matchCode"),
                      (lookup["client_purpose"] as? String ?? "device_login") == "device_login"
                else { throw SyncFailure.identity }
                let review = SyncTVApproval(name: owner.name, tvID: owner.tvID, platform: owner.platform,
                                            account: current.displayLabel, code: DeviceUserCode.display(code))
                guard await confirm(review) else { throw CancellationError() }
                try Task.checkCancellation()
                try await owner.record(in: self, account: current, binding: binding.syncEncoded)
                let approved = try await server.request("POST", "/api/v2/auth/device/approve", headers: headers,
                                                        body: ["code": code])
                guard approved["status"] as? String == "approved" else { throw SyncFailure.unavailable }
                let response = try await relay.next("serverResult")
                guard response["serverURL"] as? String == server.base,
                      let status = PairingServerStatus(rawValue: try response.syncString("status"))
                else { throw SyncFailure.malformed }
                result(account, status == .signedIn)
                if status == .signedIn { successes += 1 }
            }
            var ready = true
            if successes > 0, enabled {
                do {
                    if let inbox = try await owner.open(in: self) {
                        try await relay.send("tvInbox", JSONEncoder().encode(inbox).syncObject)
                        let reply = try await relay.next("tvFingerprints")
                        guard let values = reply["fingerprints"] as? [String] else { throw SyncFailure.malformed }
                        try await owner.save(in: self, inbox: inbox, values: values)
                    } else { ready = false }
                } catch where Self.storeUnavailable(error) { ready = false }
            }
            try await relay.finish()
            return ready
        } catch {
            try? await relay.send("cancel", ["reason": error is CancellationError ? "user_cancelled" : "protocol_error"])
            throw error
        }
    }
}

extension SyncAccount {
    var tvEndpoints: [[String: String]] {
        let candidates = routes ?? [SyncAddress(address, reached: true)]
        return candidates.filter { (try? SyncTransport($0.url)) != nil }
            .map { ["url": $0.url, "kind": $0.kind] }
    }
}
#endif
