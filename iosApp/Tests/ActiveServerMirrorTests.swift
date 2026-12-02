import XCTest
@testable import Silo

/// iOS and macOS keep the active server in the registry record, and
/// `AccountScope.current` and the app extensions read it from the defaults
/// mirrors. Launch rewrites those mirrors from the record, so an install
/// whose mirrors went missing or stale gets its account scope back.
/// tvOS loads the mirror as its source of truth and is not covered here.
#if !os(tvOS)
@MainActor
final class ActiveServerMirrorTests: XCTestCase {
    private let accountId = "6F1C2A4E-8D3B-4C55-9A0E-2B7D1E3F4A5C"

    /// An install that chose its server before the ID mirror existed, and
    /// has only signed in again since, had no mirror at all.
    func testLaunchWritesAMissingMirrorIntoTheAppGroupSuite() throws {
        let h = try makeDefaults()
        let server = entry("https://media.example")
        try saveRegistry(h.defaults, active: server, entries: [server])
        try select(server, in: h.defaults)
        XCTAssertNil(AccountScope.current(defaults: h.defaults))

        _ = makeRegistry(h)

        XCTAssertEqual(h.suite.string(forKey: SharedStorage.activeServerIdKey), server.id)
        XCTAssertEqual(h.suite.string(forKey: SharedStorage.serverUrlKey), server.url)
        XCTAssertEqual(
            AccountScope.current(defaults: h.defaults),
            AccountScope(serverId: server.id, localAccountId: accountId, profileId: "profile-a")
        )
    }

    /// A switch interrupted before the registry saved leaves the mirrors on
    /// the destination while the record keeps the previous server.
    func testLaunchReplacesAStaleMirrorWithTheSavedActiveServer() throws {
        let h = try makeDefaults()
        let saved = entry("https://media.example")
        let other = entry("https://other.example")
        try saveRegistry(h.defaults, active: saved, entries: [saved, other])
        h.suite.set(other.id, forKey: SharedStorage.activeServerIdKey)
        h.suite.set(other.url, forKey: SharedStorage.serverUrlKey)

        _ = makeRegistry(h)

        XCTAssertEqual(h.suite.string(forKey: SharedStorage.activeServerIdKey), saved.id)
        XCTAssertEqual(h.suite.string(forKey: SharedStorage.serverUrlKey), saved.url)
    }

    /// A pairing stopped before the registry committed leaves the saved ID
    /// beside the other server's URL, whose credentials the extension still
    /// holds. The URL stays until the token store mirrors again.
    func testLaunchLeavesAnotherServersURLWhenTheIDMirrorMatches() throws {
        let h = try makeDefaults()
        let saved = entry("https://media.example")
        let paired = entry("https://other.example")
        try saveRegistry(h.defaults, active: saved, entries: [saved, paired])
        h.suite.set(saved.id, forKey: SharedStorage.activeServerIdKey)
        h.suite.set(paired.url, forKey: SharedStorage.serverUrlKey)

        _ = makeRegistry(h)

        XCTAssertEqual(h.suite.string(forKey: SharedStorage.activeServerIdKey), saved.id)
        XCTAssertEqual(h.suite.string(forKey: SharedStorage.serverUrlKey), paired.url)
    }

    /// The single-server state from before the registry becomes the active
    /// entry, and its mirrors are written on that same launch.
    func testLegacySingleServerMigrationWritesTheMirrors() throws {
        let h = try makeDefaults()
        h.standard.set("https://legacy.example", forKey: SharedStorage.serverUrlKey)

        let registry = makeRegistry(h)

        let id = ServerRegistry.serverId(for: ServerRegistry.normalize(url: "https://legacy.example"))
        XCTAssertEqual(registry.activeServerId, id)
        XCTAssertEqual(h.suite.string(forKey: SharedStorage.activeServerIdKey), id)
        XCTAssertEqual(h.suite.string(forKey: SharedStorage.serverUrlKey), registry.activeServerUrl)
    }

    /// A legacy migration that could not save leaves no active entry. The
    /// URL it reads stays in place so the next launch can retry.
    func testLaunchWithoutAnActiveEntryLeavesTheMirrorsAlone() throws {
        let h = try makeDefaults()
        h.standard.set("https://legacy.example", forKey: SharedStorage.serverUrlKey)

        let registry = makeRegistry(h, persists: false)

        XCTAssertNil(registry.activeServerId)
        XCTAssertEqual(h.standard.string(forKey: SharedStorage.serverUrlKey), "https://legacy.example")
        XCTAssertNil(h.suite.string(forKey: SharedStorage.activeServerIdKey))
    }

    // MARK: - Helpers

    private struct Harness {
        let suite: UserDefaults
        let standard: UserDefaults
        let keychain: SharedKeychain
        var defaults: SharedDefaults { SharedDefaults(suite: suite, standard: standard) }
    }

    /// Separate App Group and standard domains: a value only in the standard
    /// domain reads back through `SharedDefaults` but never reaches an
    /// extension.
    private func makeDefaults() throws -> Harness {
        let name = "ActiveServerMirrorTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: "\(name).suite"))
        let standard = try XCTUnwrap(UserDefaults(suiteName: "\(name).standard"))
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let accountIndex = keychain.withAudience(.userIndependent)
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: "\(name).suite")
            UserDefaults().removePersistentDomain(forName: "\(name).standard")
            // Account migration saves an empty index while the registry loads.
            _ = accountIndex.delete(SharedStorage.accountIndexAccount)
            _ = accountIndex.delete(SharedStorage.accountIndexBackupAccount)
        }
        return Harness(suite: suite, standard: standard, keychain: keychain)
    }

    private func makeRegistry(_ h: Harness, persists: Bool = true) -> ServerRegistry {
        let failingPersistence: ([ServerEntry], String?) -> Bool = { _, _ in false }
        return ServerRegistry(
            defaults: h.defaults,
            keychain: h.keychain,
            launchPreferences: ProfileLaunchPreferences(defaults: h.defaults),
            persistenceOverride: persists ? nil : failingPersistence
        )
    }

    private func entry(_ url: String) -> ServerEntry {
        ServerEntry(id: ServerRegistry.serverId(for: url), url: url, fetchedName: nil, lastUsedAt: Date())
    }

    private func saveRegistry(_ defaults: SharedDefaults, active: ServerEntry, entries: [ServerEntry]) throws {
        defaults.set(true, forKey: ServerRegistry.migratedKey)
        defaults.set(
            try JSONEncoder().encode(SavedRegistry(activeServerId: active.id, entries: entries)),
            forKey: ServerRegistry.defaultsKey
        )
    }

    private func select(_ server: ServerEntry, in defaults: SharedDefaults) throws {
        defaults.set(
            try JSONEncoder().encode(AccountSelection(serverId: server.id, localAccountId: accountId)),
            forKey: SharedStorage.activeAccountKey
        )
        defaults.set("profile-a", forKey: SharedStorage.profileIdKey)
    }
}

/// The registry's saved shape.
private struct SavedRegistry: Encodable {
    var activeServerId: String?
    var entries: [ServerEntry]
}
#endif
