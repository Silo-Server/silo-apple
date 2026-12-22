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
        var previewRedeems: [SetupCodeRedeem] = []
        func previewSetupCode(_ code: String, redeem: SetupCodeRedeem) async throws -> APIv2SetupCodePreview {
            previews.append(code)
            previewRedeems.append(redeem)
            return try preview.get()
        }
        func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws {
            signIns.append(code)
            methods.append(method)
            if let signIn { throw signIn }
        }
    }

    private let server = "https://media.example.com"

    /// An attempt owner with its own storage, cleaned up after the test.
    private func attempts(now: @escaping () -> Date = Date.init) -> SetupAttempt {
        let suite = "SetupCodeSignInTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return SetupAttempt(defaults: UserDefaults(suiteName: suite), now: now)
    }

    private func model(_ api: FakeAPI, holding code: String? = "code-1",
                       savedAccount: @escaping SetupCodeSignInModel.SavedAccountLookup = { _ in nil }) -> SetupCodeSignInModel {
        let attempts = attempts()
        if let code { _ = attempts.startOnSignIn(server: server, code: code) }
        return SetupCodeSignInModel(api: api, attempts: attempts, savedAccount: savedAccount)
    }

    private func saved(_ id: String, _ username: String, expired: Bool = false) -> SavedAccountSummary {
        SavedAccountSummary(Account(localAccountId: id, serverId: "server-1", origin: "https://media.example.com",
                                    username: username, accessToken: "t", refreshToken: nil, epoch: UUID(),
                                    cachedProfiles: [], needsSignIn: expired))
    }

    /// The preview names the account by username, unique on the server
    /// without regard to case; with two accounts saved, the right one is
    /// found, and one that must sign in again doesn't count.
    func testTheCodesAccountIsMatchedByUsernameOnTheServer() {
        let accounts = [saved("a", "Alex"), saved("b", "sam")]
        XCTAssertEqual(SetupCodeSignInModel.matchingAccount(named: "alex", among: accounts)?.localAccountId, "a")
        XCTAssertEqual(SetupCodeSignInModel.matchingAccount(named: "Sam", among: accounts)?.localAccountId, "b")
        XCTAssertNil(SetupCodeSignInModel.matchingAccount(named: "test2", among: accounts))
        XCTAssertNil(SetupCodeSignInModel.matchingAccount(named: "alex", among: [saved("a", "Alex", expired: true)]))
    }

    /// Same person: the model asks for a switch to their account and never
    /// redeems the code. (It doesn't switch accounts itself; the sign-in
    /// screen does, and reports back with `switchEnded`, covered in
    /// SetupAttemptTests.)
    func testACodeForASignedInAccountAsksForASwitchWithoutRedeeming() async {
        let api = FakeAPI()
        let model = model(api) { name in name == "Alex" ? ("a", "server-1") : nil }
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .alreadySignedIn(name: "Alex", accountId: "a", serverId: "server-1"))
        XCTAssertTrue(model.hidesOtherSignIn)
        let signedIn = await model.continueSignIn()
        XCTAssertFalse(signedIn)
        XCTAssertTrue(api.signIns.isEmpty, "the code is never redeemed")
    }

    /// Different person, with two accounts already saved: Continue as them,
    /// and the tap redeems the code to add them.
    func testACodeForSomeoneElseOnTheServerOffersContinue() async {
        let api = FakeAPI()
        api.preview = .success(APIv2SetupCodePreview(accountName: "test2", expiresIn: 600))
        let accounts = [saved("a", "Alex"), saved("b", "sam")]
        let model = model(api) { name in
            SetupCodeSignInModel.matchingAccount(named: name, among: accounts).map { ($0.localAccountId, "server-1") }
        }
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "test2"))
        let signedIn = await model.continueSignIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(api.signIns, ["code-1"])
    }

    func testAHeldCodeIsPreviewedAndOfferedWithoutSpendingIt() async {
        let api = FakeAPI()
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertEqual(api.previews, ["code-1"])
        XCTAssertEqual(api.previewRedeems, [.session], "the preview names the redeem the tap will use")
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
        XCTAssertEqual(model.notice, .failed)
    }

    /// 503 on the tap isn't a refusal: the offer stays, with "try again later".
    func testAnUnavailableServerOnTheTapKeepsTheOffer() async {
        let api = FakeAPI()
        api.signIn = SetupCodeError.unavailable
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        _ = await model.continueSignIn()
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertEqual(model.notice, .tryLater)
    }

    /// 503 or 429 on the preview keeps the code for Try again instead of
    /// falling back to normal sign-in.
    func testAnUnavailablePreviewKeepsTheCodeForTryAgain() async {
        let api = FakeAPI()
        api.preview = .failure(SetupCodeError.unavailable)
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .tryLater(rateLimited: false))
        api.preview = .failure(SetupCodeError.rateLimited)
        await model.retry()
        XCTAssertEqual(model.state, .tryLater(rateLimited: true))
        api.preview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        await model.retry()
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertEqual(api.previews.count, 3)
        XCTAssertEqual(Set(api.previews).count, 1)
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

    /// With a code offered, the other ways to sign in wait for "Use a
    /// different account"; tapping it shows them and keeps Continue.
    func testADifferentAccountRevealsSignInAndKeepsContinue() async {
        let api = FakeAPI()
        let model = model(api)
        XCTAssertFalse(model.hidesOtherSignIn, "without a code the screen is unchanged")
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertTrue(model.hidesOtherSignIn)
        model.useDifferentAccount()
        XCTAssertFalse(model.hidesOtherSignIn)
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        let signedIn = await model.continueSignIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(api.signIns.count, 1)
    }

    /// A refused code shows normal sign-in at once.
    func testARefusedCodeShowsSignIn() async {
        let api = FakeAPI()
        api.preview = .failure(SetupCodeError.invalid)
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .refused)
        XCTAssertFalse(model.hidesOtherSignIn)
    }

    /// A scan on the sign-in screen for another server is refused.
    func testAScanForAnotherServerIsRefused() async {
        let api = FakeAPI()
        let model = model(api, holding: nil)
        await model.load(serverURL: server, serverId: "server-1")
        await model.scanned(code: "code-2", server: "https://other.example.com", currentServerURL: server)
        XCTAssertEqual(model.state, .wrongServer)
        XCTAssertTrue(api.previews.isEmpty)
    }

    /// The server's 403 `permission_denied` on a TV approval or handoff is
    /// the setup-code session signal; other refusals aren't.
    func testOnlyAPermissionDeniedRefusalIsTheSetupCodeSessionSignal() throws {
        func problem(_ status: Int, _ id: String) throws -> Error {
            let json = #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(id)","title":"x","status":\#(status),"detail":"x"}"#
            return APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(json.utf8)))
        }
        XCTAssertTrue(SetupCodeSession.refusedApproval(try problem(403, "setup_code_session_not_allowed")))
        XCTAssertTrue(SetupCodeSession.refusedApproval(try problem(403, "permission_denied")),
                      "older servers answer permission_denied")
        XCTAssertFalse(SetupCodeSession.refusedApproval(try problem(403, "forbidden")))
        XCTAssertFalse(SetupCodeSession.refusedApproval(try problem(404, "permission_denied")))
        XCTAssertFalse(SetupCodeSession.refusedApproval(URLError(.timedOut)))
        XCTAssertEqual(SiloControlHandoffError.sessionCantHandOff.errorDescription,
                       AppLanguage.string(.signInSetupCodeCantHandOff))
    }


    /// The real client turns the server's refusals into the answers the
    /// screen handles: 404 is a refused code, 429 and 503 mean try later.
    /// (Without them accepted, the HTTP client threw first and a used code
    /// read as a generic failure.)
    func testTheClientMapsTheServersRefusals() async throws {
        let name = "SetupCodeSignInTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "server")
        await tokens.setServerUrl("https://media.example")
        let stub = APIv2TestStub()
        let api = APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens),
            tokenStore: tokens, isUpdateRequired: { false })
        let identity = await tokens.refreshAccountIdentity()
        let account = try XCTUnwrap(identity)
        func problem(_ status: Int, _ id: String) -> APIv2TestStub.Reply {
            .json(status, #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(id)","title":"x","status":\#(status),"detail":"x"}"#)
        }
        stub.sequence([problem(404, "app_code_invalid"), problem(429, "rate_limited"),
                       problem(503, "dependency_unavailable"),
                       .json(200, #"{"account_name":"Alex","expires_in":600}"#)])
        for expected in [SetupCodeError.invalid, .rateLimited, .unavailable] {
            do {
                _ = try await api.previewSetupCode("code-1", redeem: .session, expectedAccount: account)
                XCTFail("expected \(expected)")
            } catch let error as SetupCodeError {
                XCTAssertEqual(error, expected)
            }
        }
        let preview = try await api.previewSetupCode("code-1", redeem: .session, expectedAccount: account)
        XCTAssertEqual(preview.accountName, "Alex")
        // The preview asks for the session redeem's refusals.
        let body = try XCTUnwrap(stub.requests.last?.body)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String],
                       ["code": "code-1", "redeem": "session"])
        XCTAssertEqual(stub.requestedPaths.count, 4)
    }


    /// No code goes to a server whose identity isn't established: the
    /// capability must name the deployment the app connected to.
    func testACodeIsNotSentWithoutBothIdentities() async {
        let missingCapabilityID = FakeAPI()
        missingCapabilityID.capability = APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: nil)
        let first = model(missingCapabilityID)
        await first.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(first.state, .failed)
        XCTAssertFalse(first.offersScan)
        XCTAssertTrue(missingCapabilityID.previews.isEmpty)

        let unknownConnected = FakeAPI()
        let second = model(unknownConnected)
        await second.load(serverURL: server, serverId: nil)
        XCTAssertEqual(second.state, .failed)
        XCTAssertTrue(unknownConnected.previews.isEmpty)
    }

    /// A code brought here is claimed before discovery can answer, so the
    /// fields and browser sign-in wait while it is checked.
    func testTheFieldsWaitWhileACodeIsChecked() {
        let model = model(FakeAPI())
        XCTAssertFalse(model.hidesOtherSignIn)
        model.claim(serverURL: server)
        XCTAssertEqual(model.state, .checking)
        XCTAssertTrue(model.hidesOtherSignIn)
        XCTAssertTrue(model.holdsBackAutoStart)
    }

    /// Offline on the preview keeps the code for Try again.
    func testAnOfflinePreviewKeepsTheCode() async {
        let api = FakeAPI()
        api.preview = .failure(URLError(.notConnectedToInternet))
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .tryLater(rateLimited: false))
        api.preview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        await model.retry()
        XCTAssertEqual(model.state, .offer(name: "Alex"))
    }

    /// An offer past the preview's expires_in isn't sent.
    func testAnExpiredOfferIsNotSent() async {
        let api = FakeAPI()
        api.preview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 0))
        let model = model(api)
        await model.load(serverURL: server, serverId: "server-1")
        let signedIn = await model.continueSignIn()
        XCTAssertFalse(signedIn)
        XCTAssertEqual(model.state, .refused)
        XCTAssertTrue(api.signIns.isEmpty)
    }


    /// "Scan the code on your computer" needs a server that makes setup
    /// codes as well as accepting them; a first-step server only accepts
    /// them. A code brought by link, the App Clip, paste or scan still works
    /// wherever `setup_code_sign_in` is true. A missing `setup_codes` is false.
    func testTheScanButtonNeedsBothFlagsButACodeNeedsOnlySignIn() async {
        let cases: [(signIn: Bool?, codes: Bool?, scan: Bool, offer: Bool)] = [
            (true, true, true, true),
            (true, false, false, true),
            (true, nil, false, true),
            (false, true, false, false),
            (false, false, false, false),
        ]
        for c in cases {
            let label = "sign_in \(String(describing: c.signIn)), codes \(String(describing: c.codes))"
            let withoutCode = FakeAPI()
            withoutCode.capability = APIv2SetupCodeCapability(setupCodeSignIn: c.signIn, setupCodes: c.codes, serverId: "server-1")
            let plain = model(withoutCode, holding: nil)
            await plain.load(serverURL: server, serverId: "server-1")
            XCTAssertEqual(plain.offersScan, c.scan, label)

            let withCode = FakeAPI()
            withCode.capability = withoutCode.capability
            let linked = model(withCode)
            await linked.load(serverURL: server, serverId: "server-1")
            XCTAssertEqual(linked.state == .offer(name: "Alex"), c.offer, label)
            XCTAssertEqual(linked.offersScan, c.scan, label)
        }
    }
}
