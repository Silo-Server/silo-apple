import Foundation
import XCTest
@testable import Silo

#if os(tvOS)
/// Everyone who uses an Apple TV shares one server list, in the Keychain, and
/// each keeps their own active server in their own defaults.
@MainActor
final class AppleTVActiveServerTests: XCTestCase {
    /// A launch that can't read the list shows server setup. The next one that
    /// can has to open this person's server, not the one somebody else used
    /// last, unless this person's account is gone: another person's account on
    /// that server must not open in its place.
    func testALaunchThatCannotReadTheServerListKeepsThisPersonsServer() throws {
        let name = "AppleTVActiveServerTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: "\(name).suite"))
        let standard = try XCTUnwrap(UserDefaults(suiteName: "\(name).standard"))
        let defaults = SharedDefaults(suite: suite, standard: standard)
        let keychain = SharedKeychain(service: name, accessGroup: SharedStorage.keychainAccessGroup)
        let accounts = AccountStore(keychain: keychain, defaults: defaults)
        let sharedItems = keychain.withAudience(.userIndependent)
        let list = SharedStorage.keychainAccountPrefix + "serverRegistry.v2"
        func server(_ url: String, lastUsedAt: Date) -> ServerEntry {
            ServerEntry(id: ServerRegistry.serverId(for: url), url: url, fetchedName: nil, lastUsedAt: lastUsedAt)
        }
        let mine = server("https://mine.example", lastUsedAt: Date(timeIntervalSinceNow: -3600))
        let theirs = server("https://theirs.example", lastUsedAt: Date())
        addTeardownBlock {
            _ = try? accounts.removeServer(mine.id)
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
        func signIn(_ username: String, userId: String) throws -> Account {
            try accounts.saveSignIn(serverId: mine.id, origin: mine.url, serverUserId: userId, username: username,
                                    accessToken: "access", refreshToken: "refresh", replacingOtherAccounts: false).account
        }
        /// Any failed read of the list takes the same path in `load`.
        func launchAfterAnUnreadableOne() throws -> ServerRegistry {
            let stored = try XCTUnwrap(sharedItems.get(list))
            XCTAssertTrue(sharedItems.set("unreadable", for: list))
            XCTAssertNil(launch().activeServerId)
            XCTAssertTrue(sharedItems.set(stored, for: list))
            return launch()
        }

        let saved = launch()
        saved.addOrUpdate(mine)
        saved.addOrUpdate(theirs)
        defaults.set(mine.id, forKey: SharedStorage.activeServerIdKey)
        defaults.set(mine.url, forKey: SharedStorage.serverUrlKey)
        let account = try signIn("sam", userId: "1")
        XCTAssertTrue(accounts.select(account))
        XCTAssertEqual(launch().activeServerId, mine.id)

        let next = try launchAfterAnUnreadableOne()
        XCTAssertEqual(next.activeServerId, mine.id)
        XCTAssertEqual(Set(next.entries.map(\.id)), [mine.id, theirs.id], "no saved server is lost")
        XCTAssertEqual(defaults.string(forKey: SharedStorage.serverUrlKey), mine.url)

        // An account that can't be read isn't a missing one.
        let record = SharedStorage.accountRecordAccount(serverID: mine.id, localAccountID: account.localAccountId)
        let storedRecord = try XCTUnwrap(sharedItems.get(record))
        XCTAssertTrue(sharedItems.set("unreadable", for: record))
        XCTAssertEqual(try launchAfterAnUnreadableOne().activeServerId, mine.id)
        XCTAssertTrue(sharedItems.set(storedRecord, for: record))

        // Somebody with their own account on this server signs that one out.
        _ = try signIn("alex", userId: "2")
        try accounts.signOut(account.localAccountId, onServer: mine.id)
        XCTAssertEqual(try launchAfterAnUnreadableOne().activeServerId, theirs.id)
    }
}
#endif
