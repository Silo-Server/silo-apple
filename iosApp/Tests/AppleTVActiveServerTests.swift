import Foundation
import XCTest
@testable import Silo

#if os(tvOS)
/// Everyone who uses an Apple TV shares one server list, in the Keychain, and
/// each keeps their own active server in their own defaults.
@MainActor
final class AppleTVActiveServerTests: XCTestCase {
    /// A launch that can't read the list shows server setup. The next one that
    /// can has to open this person's server, not the one somebody else used last.
    func testALaunchThatCannotReadTheServerListKeepsThisPersonsServer() throws {
        let name = "AppleTVActiveServerTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: "\(name).suite"))
        let standard = try XCTUnwrap(UserDefaults(suiteName: "\(name).standard"))
        let defaults = SharedDefaults(suite: suite, standard: standard)
        let keychain = SharedKeychain(service: name, accessGroup: SharedStorage.keychainAccessGroup)
        let sharedItems = keychain.withAudience(.userIndependent)
        let list = SharedStorage.keychainAccountPrefix + "serverRegistry.v2"
        addTeardownBlock {
            UserDefaults().removePersistentDomain(forName: "\(name).suite")
            UserDefaults().removePersistentDomain(forName: "\(name).standard")
            for account in [list, SharedStorage.accountIndexAccount, SharedStorage.accountIndexBackupAccount] {
                sharedItems.delete(account)
            }
        }
        func launch() -> ServerRegistry {
            ServerRegistry(defaults: defaults, keychain: keychain,
                           launchPreferences: ProfileLaunchPreferences(defaults: defaults))
        }
        func server(_ url: String, lastUsedAt: Date) -> ServerEntry {
            ServerEntry(id: ServerRegistry.serverId(for: url), url: url, fetchedName: nil, lastUsedAt: lastUsedAt)
        }

        let mine = server("https://mine.example", lastUsedAt: Date(timeIntervalSinceNow: -3600))
        let theirs = server("https://theirs.example", lastUsedAt: Date())
        let saved = launch()
        saved.addOrUpdate(mine)
        saved.addOrUpdate(theirs)
        defaults.set(mine.id, forKey: SharedStorage.activeServerIdKey)
        defaults.set(mine.url, forKey: SharedStorage.serverUrlKey)
        defaults.set(try JSONEncoder().encode(AccountSelection(serverId: mine.id, localAccountId: UUID().uuidString)),
                     forKey: SharedStorage.activeAccountKey)
        XCTAssertEqual(launch().activeServerId, mine.id)

        // Any failed read of the list takes the same path in `load`.
        let stored = try XCTUnwrap(sharedItems.get(list))
        XCTAssertTrue(sharedItems.set("unreadable", for: list))
        XCTAssertNil(launch().activeServerId)
        XCTAssertTrue(sharedItems.set(stored, for: list))

        let next = launch()
        XCTAssertEqual(next.activeServerId, mine.id)
        XCTAssertEqual(Set(next.entries.map(\.id)), [mine.id, theirs.id], "no saved server is lost")
        XCTAssertEqual(defaults.string(forKey: SharedStorage.serverUrlKey), mine.url)
    }
}
#endif
