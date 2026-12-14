#if !os(tvOS)
import Foundation

extension SyncStore {
    func setupTV(link: String, account: SyncAccount) async throws {
        try await refresh()
        guard let current = accounts.first(where: { $0.id == account.id }), current.join == account.join,
              let local = try AccountStore.shared.accounts().first(where: {
                  $0.serverUserId == current.account && current.contains($0.origin) && $0.isSignedIn
              }), let token = local.accessToken else { throw SyncFailure.identity }
        let relay = try SyncRelay(scanned: link)
        let hello = try await relay.select("tv")
        let tvID = try hello.syncString("tvDeviceId")
        let platform = try hello.syncString("tvPlatform")
        let name = try hello.syncString("tvName")
        let server = try await current.connect(key: false, preferred: local.origin)
        let headers = await Self.sessionHeaders(local, token: token)
        let addresses = [["url": server.base, "kind": "public"]]
        try await relay.send("pushServer", ["serverURL": server.base, "serverName": current.name,
            "serverIdentity": current.server, "accountId": current.account, "joinId": current.join,
            "accountName": current.username, "endpoints": addresses])
        let started = try await relay.next("deviceStarted")
        let binding = try started.syncBytes("binding", 32)
        let code = try started.syncString("userCode")
        let normalized = DeviceUserCode.normalized(code)
        guard DeviceUserCode.isComplete(code), started["serverURL"] as? String == server.base
        else { throw SyncFailure.malformed }
        let lookup = try await server.request("GET", "/api/v2/auth/device?code=" + normalized, headers: headers)
        guard try lookup.syncBytes("binding", 32) == binding, lookup["status"] as? String == "pending",
              lookup["temporary"] as? Bool != true, try lookup.syncString("match_code") == started.syncString("matchCode"),
              (lookup["client_purpose"] as? String ?? "device_login") == "device_login"
        else { throw SyncFailure.identity }
        let owner = try SyncLANOwner(tvID: tvID, name: name, platform: platform)
        try await owner.record(in: self, account: current, binding: binding.syncEncoded)
        let approved = try await server.request("POST", "/api/v2/auth/device/approve", headers: headers,
                                                 body: ["code": code])
        guard approved["status"] as? String == "approved" else { throw SyncFailure.unavailable }
        let result = try await relay.next("serverResult")
        guard result["serverURL"] as? String == server.base, result["status"] as? String == "signedIn"
        else { throw SyncFailure.unavailable }
        if let inbox = try await owner.open(in: self) {
            try await relay.send("tvInbox", JSONEncoder().encode(inbox).syncObject)
            let reply = try await relay.next("tvFingerprints")
            guard let values = reply["fingerprints"] as? [String] else { throw SyncFailure.malformed }
            try await owner.save(in: self, inbox: inbox, values: values)
        }
        try await relay.finish()
    }
}
#endif
