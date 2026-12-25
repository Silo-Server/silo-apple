import Foundation
import Security
import XCTest
@testable import Silo

/// `getChecked` is the strict read behind canonical session authority. An
/// item that exists but cannot be decoded is a corrupt record, not an absent
/// one, and must fail closed instead of reading as "signed out".
final class SharedKeychainCheckedReadTests: XCTestCase {
    private var service = ""
    private var keychain: SharedKeychain!

    override func setUp() {
        super.setUp()
        service = "SharedKeychainCheckedReadTests.\(UUID().uuidString)"
        keychain = SharedKeychain(service: service, accessGroup: nil)
    }

    override func tearDown() {
        keychain.delete("utf8")
        keychain.delete("binary")
        super.tearDown()
    }

    func testCheckedReadDistinguishesAbsentDecodableAndUndecodableItems() throws {
        XCTAssertNil(try keychain.getChecked("utf8"), "no item is a plain nil")

        XCTAssertTrue(keychain.set("value", for: "utf8"))
        XCTAssertEqual(try keychain.getChecked("utf8"), "value")

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "binary",
            kSecValueData as String: Data([0xFF, 0xFE, 0xFD]),
        ]
        XCTAssertEqual(SecItemAdd(query as CFDictionary, nil), errSecSuccess)

        XCTAssertThrowsError(try keychain.getChecked("binary")) { error in
            XCTAssertEqual((error as? SharedKeychain.ReadError)?.status, errSecDecode)
        }
        XCTAssertNil(keychain.get("binary"), "the lenient read still treats it as no value")
    }

    /// A build without the shared group's entitlement keeps its items in the
    /// app's own group. The first read by a build that has it moves them to
    /// the shared group, and must not delete the copy it just wrote.
    func testAValueMovedOutOfTheAppsOwnGroupSurvivesTheMove() throws {
        let sharedGroup = try XCTUnwrap(SharedStorage.keychainAccessGroup)
        let ownGroup = String(sharedGroup.dropLast(".shared".count))
        let older = SharedKeychain(service: service, accessGroup: ownGroup)
        let shared = SharedKeychain(service: service, accessGroup: sharedGroup)
        defer { older.delete("moved"); shared.delete("moved") }
        XCTAssertTrue(older.set("value", for: "moved"))

        XCTAssertEqual(shared.get("moved"), "value")

        XCTAssertEqual(shared.get("moved"), "value", "still there on the next read")
        // The strict read looks only in its own group; `get` would move the
        // value back.
        XCTAssertNil(try older.getChecked("moved"), "and only in the shared group")
    }
}
