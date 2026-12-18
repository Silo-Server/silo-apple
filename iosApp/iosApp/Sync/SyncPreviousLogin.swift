#if !os(tvOS)
import Foundation

/// A hint for the account picker, never a membership or a session. V1 and
/// v2 share the installation's local encryption key, but no signing keys.
struct SyncPreviousLogin: Codable, Equatable, Identifiable {
    let server: String
    let name: String
    let account: String
    let username: String
    let routes: [SyncAddress]
    let pin: Data?

    var id: String { server + "/" + account }
    var address: String? { routes.first(where: \.reached)?.url }
    var label: String { SyncAccount.label(username: username, server: name) }

    // Intentionally do not decode remote, keys, pending enrollments, TV
    // invitations or other work that was authorized for the old record.
    private struct PreviousVault: Decodable {
        let id: String
        let listBytes: Data
        let uncertainDelete: Int?
    }

    static func read(_ bytes: Data, key: Data) throws -> [Self]? {
        let aad = Data("org.siloserver.silo.sync.local.v1".utf8)
        guard let data = try? SyncCrypto.open(bytes, key: key, aad: aad),
              let previous = try? JSONDecoder().decode(PreviousVault.self, from: data) else {
            throw SyncFailure.legacySync
        }
        _ = try Data(syncEncoded: previous.id, length: 16)
        let list = try previous.listBytes.syncObject
        guard try list.syncNumber("format") == 1, try list.syncNumber("version") > 0,
              var removed = list["removed"] as? SyncJSON, let profiles = list["profiles"] as? SyncJSON
        else { throw SyncFailure.unsupported }
        _ = try list.syncBytes("wrap_secret", 32)
        _ = try profiles.syncObjects("items")
        for field in ["devices", "openers", "apps"] { _ = try list.syncObjects(field) }
        let oldServers = try list.syncObjects("servers")
        let removedServers = try removed.syncObjects("servers")
        let removedAccounts = try removed.syncObjects("accounts")
        guard previous.uncertainDelete == nil else { return [] }
        if oldServers.isEmpty && removedServers.isEmpty && removedAccounts.isEmpty { return nil }
        for server in oldServers {
            _ = try server.syncString("server_id")
            _ = try server.syncObjects("addresses")
            for account in try server.syncObjects("accounts") { _ = try account.syncString("account_id") }
        }
        // Apply the existing server and account removal cutoffs, including
        // ties and later rejoins. Do not interpret any v1 cryptographic fields.
        let servers = try SyncMerge.servers(list, [:], removed: &removed)
        return try servers.flatMap { server -> [Self] in
            let id = try server.syncString("server_id")
            let routes = try server.syncObjects("addresses").map(SyncAddress.init).filter {
                (try? SyncWireAddress.typed($0.url)) == $0.url
            }
            let pin = try (server["tls_pin"] as? String).map { try Data(syncEncoded: $0, length: 32) }
            return try server.syncObjects("accounts").map { entry in
                let user = try entry.syncString("account_id")
                return Self(server: id, name: ServerIdentity.usable(server["name"] as? String) ?? id,
                            account: user, username: ServerIdentity.usable(entry["name"] as? String) ?? user,
                            routes: routes, pin: pin)
            }
        }
    }
}
#endif
