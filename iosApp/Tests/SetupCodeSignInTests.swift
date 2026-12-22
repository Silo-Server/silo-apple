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

    /// Holds the capability read until released, then fails with `error`.
    private final class GatedAPI: SetupCodeSignInAPI, @unchecked Sendable {
        let base: FakeAPI
        let gate: AsyncStream<Void>
        let error: Error
        init(_ base: FakeAPI, gate: AsyncStream<Void>, then error: Error) {
            self.base = base; self.gate = gate; self.error = error
        }
        func setupCodeCapability() async throws -> APIv2SetupCodeCapability {
            for await _ in gate { break }
            throw error
        }
        func previewSetupCode(_ code: String, redeem: SetupCodeRedeem) async throws -> APIv2SetupCodePreview {
            try await base.previewSetupCode(code, redeem: redeem)
        }
        func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws {
            try await base.redeemSetupCode(code, using: method)
        }
    }

    private func model(_ api: FakeAPI, holding code: String? = "code-1",
                       savedAccount: @escaping SetupCodeSignInModel.SavedAccountLookup = { _ in nil }) -> SetupCodeSignInModel {
        let pending = PendingSetupCode()
        if let code { pending.hold(code, server: server) }
        return SetupCodeSignInModel(api: api, pending: pending, savedAccount: savedAccount)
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
    /// screen does, and reports back with `switchOpened` or
    /// `switchDidNotOpen`, covered below.)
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

    /// The saved account's session was refused during the switch: the code
    /// is still good for it, so it goes back, with its expiry and link, and
    /// the next check offers Continue (the account now needs signing in, so
    /// it no longer counts as signed in).
    func testASwitchThatDidNotOpenGivesTheCodeBack() async throws {
        let api = FakeAPI()
        let pending = PendingSetupCode()
        let expires = Date().addingTimeInterval(300)
        pending.hold("code-1", server: server, expires: expires, linkID: "link-1")
        var signedIn = true
        let model = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { name in
            signedIn && name == "Alex" ? ("a", "server-1") : nil
        })
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .alreadySignedIn(name: "Alex", accountId: "a", serverId: "server-1"))
        signedIn = false
        model.switchDidNotOpen()
        XCTAssertEqual(model.state, .none)
        let held = try XCTUnwrap(pending.take(server: server))
        XCTAssertEqual(held.code, "code-1")
        XCTAssertEqual(held.expires, expires)
        XCTAssertEqual(held.linkID, "link-1")

        pending.hold(held.code, server: server, expires: held.expires, linkID: held.linkID)
        let next = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { _ in nil })
        await next.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(next.state, .offer(name: "Alex"))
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

    func testPeekingAtAHeldCodeDoesNotTakeIt() {
        let pending = PendingSetupCode()
        pending.hold("code-1", server: server)
        XCTAssertTrue(pending.holds(server: server))
        XCTAssertFalse(pending.holds(server: "https://other.example.com"))
        XCTAssertEqual(pending.take(server: server)?.code, "code-1")
        XCTAssertFalse(pending.holds(server: server))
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

    func testPendingCodeIsForOneServerAndReadOnce() {
        let pending = PendingSetupCode()
        pending.hold("code", server: "https://media.example.com/")
        XCTAssertNil(pending.take(server: "https://other.example.com"))
        XCTAssertNil(pending.take(server: "https://media.example.com"))
        pending.hold("code", server: "https://media.example.com")
        XCTAssertEqual(pending.take(server: "https://media.example.com")?.code, "code")
        XCTAssertNil(pending.take(server: "https://media.example.com"))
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


    /// A held code is for exactly one server: no port, path or scheme
    /// change matches. Only connecting's own upgrade moves it (`follow`).
    /// It is gone at its one expiry.
    func testAHeldCodeMatchesExactlyAndExpires() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let pending = PendingSetupCode(now: { clock })
        for other in ["https://media.example:8096", "https://media.example", "http://media.example:8443",
                      "http://media.example:8096/silo"] {
            pending.hold("code-1", server: "http://media.example:8096")
            XCTAssertNil(pending.take(server: other), other)
        }
        pending.hold("code-2", server: "http://media.example:8096")
        pending.follow(from: "http://media.example:8096", to: "https://media.example")
        XCTAssertEqual(pending.take(server: "https://media.example")?.code, "code-2")
        pending.hold("code-3", server: "https://media.example")
        pending.follow(from: "https://other.example", to: "https://media.example:8443")
        XCTAssertTrue(pending.holds(server: "https://media.example"), "another server's upgrade doesn't move it")
        clock.addTimeInterval(PendingSetupCode.lifetime + 1)
        XCTAssertNil(pending.take(server: "https://media.example"))
        XCTAssertFalse(PendingSetupCode.sameServer("http://media.example:8096", "https://media.example"))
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

    /// The deployment the App Clip checked must be the one sign-in reached.
    func testTheClipsCheckedServerMustMatch() async {
        let api = FakeAPI()
        let pending = PendingSetupCode()
        pending.hold("code-1", server: server, verifiedServerID: "server-9")
        let model = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { _ in nil })
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .wrongServer)
        XCTAssertTrue(api.previews.isEmpty)

        let matching = PendingSetupCode()
        matching.hold("code-1", server: server, verifiedServerID: "server-1")
        let ok = SetupCodeSignInModel(api: api, pending: matching, savedAccount: { _ in nil })
        await ok.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(ok.state, .offer(name: "Alex"))
    }

    /// A code past its one expiry is never sent, even to preview.
    func testAnExpiredHeldCodeIsNeverPreviewed() async {
        let api = FakeAPI()
        var clock = Date(timeIntervalSince1970: 1_000)
        let pending = PendingSetupCode(now: { clock })
        pending.hold("code-1", server: server)
        let model = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { _ in nil }, now: { clock })
        model.claim(serverURL: server)
        clock.addTimeInterval(PendingSetupCode.lifetime + 1)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .refused)
        XCTAssertTrue(api.previews.isEmpty)
    }

    /// Try again doesn't restart the ten minutes: past them, nothing is sent.
    func testTryAgainKeepsTheOneExpiry() async {
        let api = FakeAPI()
        api.preview = .failure(SetupCodeError.unavailable)
        var clock = Date(timeIntervalSince1970: 1_000)
        let pending = PendingSetupCode(now: { clock })
        pending.hold("code-1", server: server)
        let model = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { _ in nil }, now: { clock })
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .tryLater(rateLimited: false))
        clock.addTimeInterval(PendingSetupCode.lifetime + 1)
        api.preview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        await model.retry()
        XCTAssertEqual(model.state, .refused)
        XCTAssertEqual(api.previews.count, 1)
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

    /// A check cut short because the screen went away puts the code back.
    func testACancelledCheckPutsTheCodeBack() async {
        let api = FakeAPI()
        api.preview = .failure(CancellationError())
        let pending = PendingSetupCode()
        pending.hold("code-1", server: server)
        let model = SetupCodeSignInModel(api: api, pending: pending, savedAccount: { _ in nil })
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .none)
        XCTAssertEqual(pending.take(server: server)?.code, "code-1")
    }

    /// A check cut short because the person left (the slot was cleared)
    /// doesn't put an abandoned code back for the next sign-in.
    func testALeftCheckDoesNotPutTheCodeBack() async {
        let api = FakeAPI()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let pending = PendingSetupCode()
        pending.hold("code-1", server: server)
        let model = SetupCodeSignInModel(api: GatedAPI(api, gate: gate, then: CancellationError()), pending: pending, savedAccount: { _ in nil })
        let check = Task { await model.load(serverURL: server, serverId: "server-1") }
        while model.state != .checking { await Task.yield() }
        pending.clear()
        open.yield()
        open.finish()
        await check.value
        XCTAssertFalse(pending.holds(server: server))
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

}
