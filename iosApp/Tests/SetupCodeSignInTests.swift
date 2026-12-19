import Foundation
import XCTest
@testable import Silo

/// One-tap sign-in with a setup code (D1, contract C1's session redeem):
/// preview first, redeem only on the tap, and normal sign-in on anything else.
@MainActor
final class SetupCodeSignInTests: XCTestCase {
    private final class FakeAPI: SetupCodeSignInAPI, @unchecked Sendable {
        var capability = APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: "server-1")
        var capabilityError: Error?
        var preview: Result<APIv2SetupCodePreview, Error> = .success(
            APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        var signIn: Error?
        var previews: [String] = []
        var signIns: [String] = []
        var methods: [SetupCodeRedeem] = []

        func setupCodeCapability() async throws -> APIv2SetupCodeCapability {
            if let capabilityError { throw capabilityError }
            return capability
        }
        func previewSetupCode(_ code: String) async throws -> APIv2SetupCodePreview {
            previews.append(code)
            return try preview.get()
        }
        func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws {
            signIns.append(code)
            methods.append(method)
            if let signIn { throw signIn }
        }
    }

    private let server = "https://media.example.com"

    private func model(_ api: FakeAPI, holding code: String? = "code-1") -> SetupCodeSignInModel {
        let pending = PendingSetupCode()
        if let code { pending.hold(code, server: server) }
        return SetupCodeSignInModel(api: api, pending: pending)
    }

    func testAHeldCodeIsPreviewedAndOfferedWithoutSpendingIt() async {
        let api = FakeAPI()
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertEqual(api.previews, ["code-1"])
        XCTAssertTrue(api.signIns.isEmpty)
    }

    func testTheTapRedeems() async {
        let api = FakeAPI()
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        let signedIn = await model.continueSignIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(api.signIns, ["code-1"])
        XCTAssertEqual(api.methods, [.session])
    }

    /// The redeem comes from the capability alone (C1), and the session
    /// redeem stays the default where Sync is off, before and after Sync.
    func testTheRedeemIsChosenFromTheCapability() {
        let sessionOnly = APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, appCodes: false)
        let both = APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, appCodes: true)
        let syncOnly = APIv2SetupCodeCapability(setupCodeSignIn: nil, setupCodes: true, appCodes: true)
        let neither = APIv2SetupCodeCapability(setupCodeSignIn: nil, setupCodes: true, appCodes: nil)
        // This build: no Sync, so always the session redeem.
        XCTAssertEqual(SetupCodeRedeem.choose(sessionOnly), .session)
        XCTAssertEqual(SetupCodeRedeem.choose(both), .session)
        XCTAssertNil(SetupCodeRedeem.choose(syncOnly))
        XCTAssertNil(SetupCodeRedeem.choose(neither))
        // A build with Sync: the app-key redeem only where Sync enrollment is on.
        XCTAssertEqual(SetupCodeRedeem.choose(both, appSupportsSync: true), .appKey)
        XCTAssertEqual(SetupCodeRedeem.choose(sessionOnly, appSupportsSync: true), .session)
        XCTAssertEqual(SetupCodeRedeem.choose(syncOnly, appSupportsSync: true), .appKey)
    }

    /// Expired, used or refused: normal sign-in, and a scan of a new code.
    func testARefusedCodeFallsBack() async {
        let api = FakeAPI()
        api.preview = .failure(SetupCodeError.invalid)
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .refused)
        XCTAssertTrue(model.offersScan)
    }

    /// The code was used elsewhere between the preview and the tap.
    func testACodeSpentBeforeTheTapFallsBack() async {
        let api = FakeAPI()
        api.signIn = SetupCodeError.invalid
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        let signedIn = await model.continueSignIn()
        XCTAssertFalse(signedIn)
        XCTAssertEqual(model.state, .refused)
    }

    /// A network failure on the tap keeps the offer to try again.
    func testANetworkFailureKeepsTheOffer() async {
        let api = FakeAPI()
        api.signIn = URLError(.notConnectedToInternet)
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        _ = await model.continueSignIn()
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertTrue(model.failedOnce)
    }

    /// A different deployment answering at this address gets no one-tap:
    /// the capability's server_id is checked before the code is previewed.
    func testAnotherDeploymentAtThisAddressIsRefused() async {
        let api = FakeAPI()
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-2")
        XCTAssertEqual(model.state, .wrongServer)
        XCTAssertFalse(model.offersScan)
        XCTAssertTrue(api.previews.isEmpty)
    }

    /// Without the capability the code is dropped unread and nothing is shown.
    func testWithoutTheCapabilityTheCodeIsNotUsed() async {
        let api = FakeAPI()
        api.capability = APIv2SetupCodeCapability(setupCodeSignIn: nil, setupCodes: true)
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .none)
        XCTAssertFalse(model.offersScan)
        XCTAssertTrue(api.previews.isEmpty)
    }

    func testUsingADifferentAccountDropsTheCode() async {
        let api = FakeAPI()
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        model.useDifferentAccount()
        let signedIn = await model.continueSignIn()
        XCTAssertFalse(signedIn)
        XCTAssertTrue(api.signIns.isEmpty)
    }

    /// A scan on the sign-in screen for another server is refused.
    func testAScanForAnotherServerIsRefused() async {
        let api = FakeAPI()
        let model = model(api, holding: nil)
        await model.load(serverURL: server, serverId: "server-1")
        await model.scanned(code: "code-2", server: "https://other.example.com", currentServerURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .wrongServer)
        XCTAssertTrue(api.previews.isEmpty)
    }

    func testPendingCodeIsForOneServerAndReadOnce() {
        let pending = PendingSetupCode()
        pending.hold("code", server: "https://media.example.com/")
        XCTAssertNil(pending.take(server: "https://other.example.com"))
        XCTAssertNil(pending.take(server: "https://media.example.com"))
        pending.hold("code", server: "https://media.example.com")
        XCTAssertEqual(pending.take(server: "https://media.example.com"), "code")
        XCTAssertNil(pending.take(server: "https://media.example.com"))
    }
}
