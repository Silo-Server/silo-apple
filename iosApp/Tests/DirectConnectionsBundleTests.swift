import CryptoKit
import Security
import SiloDirect
import XCTest

/// The Silo Direct bundle itself, inside the app: that it links, that its Go
/// library runs in this process, and that its node key store works with the
/// app's signature and entitlements. The bundle's own checks run on the iOS
/// simulator only; on macOS the data protection keychain needs a signed,
/// provisioned process, which the Mac test host is.
///
/// Creating a client opens nothing on the network.
final class DirectConnectionsBundleTests: XCTestCase {
    private let baseURL = URL(string: "https://silo.example")!
    private var storageKey = ""

    override func setUp() {
        storageKey = "silo-apple-tests:\(UUID().uuidString)"
    }

    override func tearDown() {
        // The bundle keeps a client's node key for the next sign-in and has
        // no call that deletes one. This is its item: a generic password
        // under the service below, named by the storage key's SHA-256.
        let account = SHA256.hash(data: Data(storageKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "shunpike.node-key",
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ] as CFDictionary)
        // Every test here makes a client, so there is a key to delete. A
        // miss means the bundle renamed its item and these keys now pile up.
        XCTAssertEqual(status, errSecSuccess, "the test's node key was found and deleted")
    }

    /// A new client reports a status before any capability document: no
    /// engine, the regular path, and nothing for the app to do.
    func testAClientIsCreatedAndReportsItsFirstStatus() async throws {
        let client = try await SiloDirectClient(baseURL: baseURL, deviceID: "device-1", storageKey: storageKey)
        let status = try await client.status()
        XCTAssertEqual(status.engine, .off)
        XCTAssertEqual(status.advice, .regular)
        XCTAssertEqual(status.actions, [])
        await client.close()
    }

    /// The first status a stream yields is the current one, and the stream
    /// ends when the client closes.
    func testTheStatusStreamYieldsTheCurrentStatusAndEndsAtClose() async throws {
        let client = try await SiloDirectClient(baseURL: baseURL, deviceID: "device-1", storageKey: storageKey)
        var statuses = client.statuses().makeAsyncIterator()
        let first = await statuses.next()
        XCTAssertEqual(first?.advice, .regular)
        await client.close()
        while await statuses.next() != nil {}
    }

    /// The node key is stored under the storage key and outlives `close()`,
    /// so the same account on the same server enrolls with the same key
    /// after the next launch. The key is read from the `enroll` action a
    /// play intent raises once a usable capability document is in.
    func testTheNodeKeyIsStoredAndFoundAgainUnderTheSameStorageKey() async throws {
        let first = try await nodeKey()
        let second = try await nodeKey()
        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("nodekey:"))
    }

    /// Makes a client, hands it a capability document that offers Direct,
    /// reports a play, and returns the node key its `enroll` action names.
    /// The engine reaches no server: it has no ticket to coordinate with,
    /// and the address is a name reserved for examples. The document names
    /// protocol revision 1, the one the pinned bundle speaks.
    private func nodeKey() async throws -> String {
        let client = try await SiloDirectClient(baseURL: baseURL, deviceID: "device-1", storageKey: storageKey)
        let document = """
        {"revision":"1","state":"available","allowed":true,"protocol_revision":"1",\
        "coordination_url":"/api/v2/direct-connections","tls_pin":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",\
        "stun_servers":[],\
        "hosts":[{"host_id":"api","node_key":"nodekey:\(String(repeating: "11", count: 32))","state":"available"}]}
        """
        try await client.setCapability(document)
        await client.setConnectionPath(.automatic)
        await client.noteIntent(.play)
        // A stream yields only on a change, so closing the client is what
        // ends the wait when no action comes.
        let timeout = Task {
            try await Task.sleep(for: .seconds(20))
            await client.close()
        }
        var found: String?
        for await status in client.statuses() {
            for case .enroll(let enroll) in status.actions { found = enroll.nodeKey }
            if found != nil { break }
        }
        timeout.cancel()
        await client.close()
        return try XCTUnwrap(found, "a play with no ticket raises an enroll action")
    }
}
