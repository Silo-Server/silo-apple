#if os(iOS)
import Foundation

/// What the viewer of this phone says when another device wants to play
/// something on it.
enum SiloRemoteAnswer {
    case always, once, never, decline
}

/// An answer that holds for every later request of the device `id`.
struct SiloRemotePermission: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let allowed: Bool
}

/// The answers this device remembers, for each account and profile on its own.
struct SiloRemotePermissions {
    private static let key = "silo.remote.permissions"
    var defaults = UserDefaults.standard

    func load(for scope: String) -> [SiloRemotePermission] {
        guard let data = defaults.dictionary(forKey: Self.key)?[scope] as? Data else { return [] }
        return (try? JSONDecoder().decode([SiloRemotePermission].self, from: data)) ?? []
    }

    func save(_ permissions: [SiloRemotePermission], for scope: String) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        all[scope] = permissions.isEmpty ? nil : try? JSONEncoder().encode(permissions)
        defaults.set(all, forKey: Self.key)
    }
}
#endif
