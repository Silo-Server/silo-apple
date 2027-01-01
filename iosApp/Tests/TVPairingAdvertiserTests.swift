#if os(tvOS)
import XCTest
@testable import Silo

/// The code step points at a phone only while phones can find this TV, which
/// the advertiser learns from its listener and Bonjour.
@MainActor
final class TVPairingAdvertiserTests: XCTestCase {
    func testAdvertisedFollowsTheListenerNotTheIntent() async throws {
        let advertiser = TVPairingAdvertiser()
        var wanted = true
        var onceStarted: Bool?
        let advertising = Task {
            await advertiser.advertise(state: .login, serverIdentity: "srv-home", while: {
                // Runs once `advertise` has started the listener and waits,
                // ahead of anything the listener reports.
                if onceStarted == nil { Task { onceStarted = advertiser.isAdvertised } }
                return wanted
            }) { _, _ in }
        }
        defer { advertising.cancel() }
        XCTAssertFalse(advertiser.isAdvertised)
        await expectEventually("Bonjour registered the TV") { advertiser.isAdvertised }
        XCTAssertEqual(onceStarted, false, "starting the listener is not enough")
        wanted = false
        await expectEventually("the TV is gone") { !advertiser.isAdvertised }
    }

    /// Without a server identity no phone could match the TV, so there is no
    /// listener, however much the screen wants one.
    func testATVWithoutAnIdentityIsNotAdvertised() async throws {
        let advertiser = TVPairingAdvertiser()
        let advertising = Task {
            await advertiser.advertise(state: .login, serverIdentity: nil, while: { true }) { _, _ in }
        }
        defer { advertising.cancel() }
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(advertiser.isAdvertised)
    }
}
#endif
