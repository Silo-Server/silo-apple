@testable import Silo
import XCTest

/// A setup attempt from start to end through its one owner (`SetupAttempt`),
/// with the real setup and sign-in models reporting to it: every way it ends,
/// a newer link at each stage, and a relaunch after each ending.
@MainActor
final class SetupAttemptTests: XCTestCase {
    private let server = "https://media.example.com"
    private let code = String(repeating: "A", count: 43)
    private let otherCode = String(repeating: "B", count: 43)
    private var suite = ""
    private var defaults: UserDefaults!
    private var clock = Date()

    override func setUp() {
        suite = "SetupAttemptTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        clock = Date()
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    /// The owner as the app has it; a new one is the app after a relaunch.
    private func owner() -> SetupAttempt {
        SetupAttempt(defaults: defaults, now: { [unowned self] in clock })
    }

    private final class API: SetupCodeSignInAPI, @unchecked Sendable {
        var capability = APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: "server-1")
        var preview: Result<APIv2SetupCodePreview, Error> = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        var previews: [String] = []
        var redeems: [String] = []
        func setupCodeCapability() async throws -> APIv2SetupCodeCapability { capability }
        func previewSetupCode(_ code: String, redeem: SetupCodeRedeem) async throws -> APIv2SetupCodePreview {
            previews.append(code)
            return try preview.get()
        }
        func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws { redeems.append(code) }
    }

    private func setup(_ owner: SetupAttempt, signedIn: Bool = false, saved: String = "",
                       check: @escaping @Sendable (String) async throws -> APIv2SetupStatus = { _ in
                           APIv2SetupStatus(needsSetup: false) }) -> ServerSetupViewModel {
        ServerSetupViewModel(checkServer: check, hasSession: { signedIn }, attempts: owner,
                             activeServerURL: { saved }, activeServerID: { "registry-1" })
    }

    private func signIn(_ owner: SetupAttempt, _ api: API,
                        savedAccount: @escaping SetupCodeSignInModel.SavedAccountLookup = { _ in nil }) -> SetupCodeSignInModel {
        SetupCodeSignInModel(api: api, attempts: owner, savedAccount: savedAccount, now: { [unowned self] in clock })
    }

    /// A link arrives, setup takes it and connects, and sign-in shows.
    private func linkToSignIn(_ owner: SetupAttempt, server: String? = nil, code: String? = nil,
                              router: AppRouter? = nil) async -> String {
        owner.start(.opened(server: server ?? self.server, code: code ?? self.code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        await setup(owner).connect(scanned: attempt.server, attempt: attempt.id, router: router ?? AppRouter())
        return attempt.id
    }

    private func assertEndedForGood(_ owner: SetupAttempt, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(owner.current, file: file, line: line)
        let relaunched = self.owner()
        XCTAssertNil(relaunched.current, "nothing comes back after a relaunch", file: file, line: line)
        XCTAssertFalse(relaunched.opensSetup(authState: .needsProfile, activeServer: server), file: file, line: line)
    }

    // MARK: Ways it ends

    func testContinueSignsInAndEndsTheAttempt() async {
        let owner = owner()
        let router = AppRouter()
        _ = await linkToSignIn(owner, router: router)
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertFalse(owner.opensSetup(authState: .needsLogin, activeServer: server), "its sign-in is showing")

        let api = API()
        let model = signIn(owner, api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        let signedIn = await model.continueSignIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(api.redeems, [code])
        assertEndedForGood(owner)
    }

    /// Confirmed finding 2: a refused code's attempt ends, so it doesn't
    /// reopen setup after a relaunch.
    func testARefusedCodeEndsTheAttempt() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        api.preview = .failure(SetupCodeError.invalid)
        let model = signIn(owner, api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .refused)
        assertEndedForGood(owner)
    }

    /// A server whose identity can't be established, or that doesn't take
    /// setup codes, ends the attempt too: normal sign-in shows.
    func testAnUnusableServerEndsTheAttempt() async {
        for capability in [APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: nil),
                           APIv2SetupCodeCapability(setupCodeSignIn: nil, setupCodes: true, serverId: "server-1"),
                           APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: "server-2")] {
            let owner = owner()
            _ = await linkToSignIn(owner)
            let api = API()
            api.capability = capability
            await signIn(owner, api).load(serverURL: server, serverId: "server-1")
            XCTAssertTrue(api.previews.isEmpty)
            assertEndedForGood(owner)
        }
    }

    /// The code's ten minutes pass before the check: never sent, and done.
    func testAnExpiredCodeIsNeverSentAndEndsTheAttempt() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        let model = signIn(owner, api)
        model.claim(serverURL: server)
        XCTAssertTrue(model.hidesOtherSignIn, "the fields wait while the code is checked")
        clock.addTimeInterval(SetupHandoff.codeLifetime + 1)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .refused)
        XCTAssertTrue(api.previews.isEmpty)
        assertEndedForGood(owner)
    }

    func testBackOrCancelEndsTheAttempt() async {
        let owner = owner()
        owner.start(.opened(server: server, code: code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let viewModel = setup(owner)
        await viewModel.connect(scanned: attempt.server, attempt: attempt.id, router: AppRouter())
        viewModel.abandonAttempt()
        assertEndedForGood(owner)
    }

    /// Reported finding 6: declining plain HTTP for the attempt's address
    /// ends it.
    func testDecliningPlainHTTPEndsTheAttempt() async {
        let owner = owner()
        owner.start(.opened(server: "http://192.168.1.20:8090", code: code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let viewModel = setup(owner)
        await viewModel.connect(scanned: attempt.server, attempt: attempt.id, router: AppRouter())
        XCTAssertNotNil(viewModel.insecurePrompt)
        viewModel.cancelInsecure()
        assertEndedForGood(owner)
    }

    /// Choosing another server on setup replaces the attempt's address.
    func testAnotherServerEndsTheAttempt() async {
        let owner = owner()
        owner.start(.opened(server: server, code: code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let viewModel = setup(owner, check: { _ in throw URLError(.cannotConnectToHost) })
        await viewModel.connect(scanned: attempt.server, attempt: attempt.id, router: AppRouter())
        viewModel.host = "https://other.example.com"
        await viewModel.connect(router: AppRouter())
        assertEndedForGood(owner)
    }

    /// A server already signed in, and no code: its profiles, and the
    /// attempt is done (it would otherwise reopen setup over and over).
    func testASignedInServerWithoutACodeEndsTheAttempt() async {
        let owner = owner()
        owner.start(.opened(server: server, code: nil, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let router = AppRouter()
        await setup(owner, signedIn: true).connect(scanned: attempt.server, attempt: attempt.id, router: router)
        XCTAssertEqual(router.authState, .needsProfile)
        assertEndedForGood(owner)
    }

    /// Ten minutes on, an attempt that never signed in stops reopening
    /// setup by itself; setup still offers its server for a while.
    func testAnAttemptStopsReopeningSetupAfterTenMinutes() {
        let owner = owner()
        owner.start(.opened(server: server, code: code, now: clock))
        XCTAssertTrue(owner.opensSetup(authState: .needsProfile, activeServer: ""))
        clock.addTimeInterval(SetupHandoffStore.reopenWindow + 1)
        XCTAssertFalse(owner.opensSetup(authState: .needsProfile, activeServer: ""))
        XCTAssertNotNil(owner.takeForSetup(hasPrefill: false))
    }

    // MARK: The same person, already signed in

    func testAConfirmedSwitchEndsTheAttemptWithTheCodeUnused() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        let model = signIn(owner, api) { _ in ("a", "registry-1") }
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .alreadySignedIn(name: "Alex", accountId: "a", serverId: "registry-1"))
        XCTAssertFalse(owner.opensSetup(authState: .needsProfile, activeServer: server),
                       "the picker the switch passes through doesn't reopen setup")
        model.switchEnded(confirmed: true, for: model.attemptID!)
        XCTAssertTrue(api.redeems.isEmpty)
        assertEndedForGood(owner)
    }

    /// Confirmed finding 3 and reported finding 5: a switch that fails for
    /// any reason (refused on the way, or found expired only by the picker)
    /// offers Continue with the code, and isn't tried again, even on a new
    /// sign-in screen.
    func testAFailedSwitchOffersContinueAndIsNotTriedAgain() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        let match: SetupCodeSignInModel.SavedAccountLookup = { _ in ("a", "registry-1") }
        let model = signIn(owner, api, savedAccount: match)
        await model.load(serverURL: server, serverId: "server-1")
        model.switchEnded(confirmed: false, for: model.attemptID!)
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        XCTAssertNotNil(owner.current?.usableCode(now: clock), "the code is still there")
        // The switch may have left the app on Change Account: setup reopens.
        XCTAssertTrue(owner.opensSetup(authState: .needsProfile, activeServer: server))
        XCTAssertFalse(owner.opensSetup(authState: .needsLogin, activeServer: server))

        let next = signIn(owner, api, savedAccount: match)
        await next.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(next.state, .offer(name: "Alex"), "no second switch")
        let signedIn = await next.continueSignIn()
        XCTAssertTrue(signedIn)
        assertEndedForGood(owner)
    }

    /// Confirmed finding 4: a switch for an older attempt that fails late
    /// leaves a newer link alone.
    func testALateFailedSwitchLeavesANewerAttemptAlone() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let model = signIn(owner, API()) { _ in ("a", "registry-1") }
        await model.load(serverURL: server, serverId: "server-1")
        let newer = owner.start(.opened(server: server, code: otherCode, now: clock))
        model.switchEnded(confirmed: false, for: model.attemptID!)
        XCTAssertEqual(owner.current?.id, newer)
        XCTAssertEqual(owner.current?.usableCode(now: clock), otherCode)
        XCTAssertEqual(owner.current?.stage, .waiting)
        model.switchEnded(confirmed: true, for: model.attemptID!)
        XCTAssertEqual(owner.current?.id, newer, "nor does a late success")
    }

    // MARK: A newer link

    func testANewerLinkWinsAtEveryStage() async {
        let owner = owner()
        // Waiting.
        let first = owner.start(.opened(server: server, code: code, now: clock))
        let second = owner.start(.opened(server: server, code: otherCode, now: clock))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(owner.current?.id, second)
        owner.finish(first)
        XCTAssertEqual(owner.current?.id, second, "finishing the older one leaves the newer")

        // Connecting: the older connect's result is stale.
        let connecting = owner.takeForSetup(hasPrefill: false)!.id
        let third = owner.start(.opened(server: server, code: code, now: clock))
        XCTAssertEqual(owner.connected(id: connecting, saved: server, signedIn: false), .stale)
        XCTAssertEqual(owner.current?.id, third)

        // Sign-in for the same server: the newer link opens setup again.
        let onSignIn = await linkToSignIn(owner)
        XCTAssertFalse(owner.opensSetup(authState: .needsLogin, activeServer: server))
        let fourth = owner.start(.opened(server: server, code: otherCode, now: clock))
        XCTAssertTrue(owner.opensSetup(authState: .needsLogin, activeServer: server))
        // The older sign-in finishing doesn't end the newer one.
        owner.finish(onSignIn)
        XCTAssertEqual(owner.current?.id, fourth)
    }

    /// A newer link while setup is still connecting to the first wins: the
    /// first connect stops and the newest starts as soon as it has.
    func testANewerLinkReplacesAConnectStillRunning() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        final class Seen: @unchecked Sendable { var servers: [String] = [] }
        let seen = Seen()
        let owner = owner()
        let viewModel = setup(owner, check: { server in
            seen.servers.append(server)
            if server.contains("first") {
                for await _ in gate { break }
                throw URLError(.cannotConnectToHost)
            }
            return APIv2SetupStatus(needsSetup: false)
        })
        let router = AppRouter()
        owner.start(.opened(server: "https://first.example.com", code: code, now: clock))
        let first = owner.takeForSetup(hasPrefill: false)!
        viewModel.replaceConnect { await viewModel.connect(scanned: first.server, attempt: first.id, router: router) }
        while !viewModel.isLoading { await Task.yield() }
        owner.start(.opened(server: "https://second.example.com", code: code, now: clock))
        let second = owner.takeForSetup(hasPrefill: false)!
        viewModel.replaceConnect { await viewModel.connect(scanned: second.server, attempt: second.id, router: router) }
        release.yield()
        release.finish()
        for _ in 0..<200 where router.authState != .needsLogin { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(router.authState, .needsLogin)
        XCTAssertEqual(owner.forSignIn(server: "https://second.example.com")?.id, second.id)
        XCTAssertEqual(seen.servers.map { ServerRegistry.normalize(url: $0) },
                       ["https://first.example.com", "https://second.example.com"])
    }

    // MARK: Where it leads

    /// Confirmed finding 1: an `http://` link that connecting upgraded to a
    /// signed-in HTTPS server keeps its code for Add Account there.
    func testAnUpgradedSignedInServerKeepsTheCode() async {
        let owner = owner()
        owner.start(.opened(server: "http://silo.example.com:8090", code: code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let viewModel = setup(owner, signedIn: true, saved: "https://silo.example.com")
        let router = AppRouter()
        await viewModel.connect(scanned: attempt.server, attempt: attempt.id, router: router)
        await viewModel.confirmInsecure(router: router)
        let current = owner.current
        XCTAssertEqual(current?.id, attempt.id)
        XCTAssertEqual(current?.usableCode(now: clock), code)
        XCTAssertNotNil(owner.forSignIn(server: "https://silo.example.com"), "sign-in on the saved address takes it")
        XCTAssertNil(owner.forSignIn(server: "http://silo.example.com:8090"))
        XCTAssertNil(owner.forSignIn(server: "https://silo.example.com:8443"))
    }

    /// The lost link: a late re-route of the launch away from the
    /// attempt's sign-in opens setup again; its own sign-in doesn't.
    func testALateReRouteOpensSetupAgain() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        XCTAssertTrue(owner.opensSetup(authState: .needsProfile, activeServer: server))
        XCTAssertTrue(owner.opensSetup(authState: .authenticated, activeServer: server))
        XCTAssertFalse(owner.opensSetup(authState: .needsLogin, activeServer: server))
        XCTAssertTrue(owner.opensSetup(authState: .needsLogin, activeServer: "https://other.example.com"),
                      "sign-in for another server gives way to the attempt")
        XCTAssertFalse(owner.opensSetup(authState: .loading, activeServer: server))
        XCTAssertFalse(owner.opensSetup(authState: .needsServerSetup, activeServer: server))
        // After a relaunch the attempt starts over, and setup opens for it.
        XCTAssertTrue(self.owner().opensSetup(authState: .needsLogin, activeServer: server))
    }

    /// The launch's expiry route can put sign-in up before setup has
    /// connected the attempt. The sign-in screen found nothing then; the
    /// owner says when the attempt reaches sign-in, and the screen takes it.
    func testASignInScreenAlreadyShowingTakesTheAttemptWhenItArrives() async {
        let owner = owner()
        let model = signIn(owner, API())
        owner.start(.opened(server: server, code: code, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        model.claim(serverURL: server)
        XCTAssertNil(model.attemptID, "still connecting: nothing to take yet")
        let before = owner.readyForSignIn
        _ = owner.connected(id: attempt.id, saved: server, signedIn: false)
        XCTAssertEqual(owner.readyForSignIn, before + 1)
        model.claim(serverURL: server)
        XCTAssertEqual(model.attemptID, attempt.id)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))
    }

    /// A server the person brought to setup another way wins over the attempt.
    func testAPrefillEndsTheAttempt() {
        let owner = owner()
        owner.start(.opened(server: server, code: code, now: clock))
        XCTAssertNil(owner.takeForSetup(hasPrefill: true))
        assertEndedForGood(owner)
    }

    /// A setup screen SwiftUI kept on after its connect got through settles
    /// when the app comes back to it, instead of hanging on "Connecting…".
    func testASetupScreenShownAgainAfterItsConnectSettles() async {
        let owner = owner()
        let viewModel = setup(owner)
        viewModel.begin { await viewModel.connect(scanned: self.server, router: AppRouter()) }
        for _ in 0..<200 where !viewModel.isLoading { await Task.yield() }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(viewModel.isLoading, "still showing the connect that got through")
        XCTAssertTrue(viewModel.settleAfterConnectLeft())
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertFalse(viewModel.settleAfterConnectLeft(), "nothing to settle")
    }

    func testOnlySetupLinksStartAnAttempt() {
        let owner = owner()
        XCTAssertFalse(SetupLinkRouting.receive(URL(string: "https://silo.example/activate?code=12345678")!, attempts: owner))
        XCTAssertNil(owner.current)
        XCTAssertEqual(owner.arrivals, 0)
    }

    // MARK: Third review

    private func provider(_ mode: String) -> APIv2AuthProvider {
        APIv2AuthProvider(id: "p-\(mode)", displayName: "Provider", mode: mode, default: false)
    }

    private func loginModel(_ owner: SetupAttempt) -> LoginViewModel {
        let calls = LoginViewModel.SignInCalls(password: { _, _ in }, network: { _ in }, browser: { _, _ in })
        return LoginViewModel(calls: calls, attempts: owner, serverURL: { [server] in server })
    }

    /// Finding 1: a code scanned on the sign-in screen starts an attempt
    /// the view model never copied. Signing in another way (password,
    /// network or browser) must end that attempt, or setup reopens for the
    /// account the person just declined.
    func testSigningInAnotherWayEndsAnAttemptScannedOnThatScreen() async {
        for method in ["password", "network", "browser"] {
            let owner = owner()
            let viewModel = loginModel(owner)
            // The screen came up with no attempt, then a code was scanned on it.
            _ = owner.startOnSignIn(server: server, code: code)
            XCTAssertNotNil(owner.current)
            let router = AppRouter()
            router.authState = .needsLogin
            switch method {
            case "password":
                viewModel.username = "sam"
                viewModel.password = "secret"
                _ = await viewModel.login(router: router)
            case "network":
                await viewModel.signInWithNetworkIdentity(provider("network"), router: router)
            default:
                await viewModel.signIn(with: provider("oauth"), router: router)
            }
            XCTAssertNil(owner.current, method)
            XCTAssertFalse(self.owner().opensSetup(authState: .needsProfile, activeServer: server), method)
        }
    }

    /// Finding 2: a link to a server that still needs setting up ends there;
    /// leaving that screen doesn't bring setup back for it.
    func testALinkToAServerThatNeedsSetupEndsThere() async {
        let owner = owner()
        owner.start(.opened(server: server, code: nil, now: clock))
        let attempt = owner.takeForSetup(hasPrefill: false)!
        let router = AppRouter()
        await setup(owner, check: { _ in APIv2SetupStatus(needsSetup: true) })
            .connect(scanned: attempt.server, attempt: attempt.id, router: router)
        XCTAssertEqual(router.path.count, 1, "the server-not-ready screen")
        assertEndedForGood(owner)
        XCTAssertNil(owner.takeForSetup(hasPrefill: false), "Change Server opens setup without it")
    }

    /// Finding 3: #1524 puts up a new sign-in screen while the switch is
    /// still running; that screen finds nothing then. When the switch
    /// fails, the owner says so, and that screen (only) previews and offers
    /// Continue.
    func testAFailedSwitchReachesASignInScreenThatCameUpDuringIt() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        let old = signIn(owner, api) { _ in ("a", "registry-1") }
        await old.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(owner.current?.stage, .switching)

        let replacement = signIn(owner, api) { _ in nil }
        replacement.claim(serverURL: server)
        XCTAssertNil(replacement.attemptID, "nothing to take while switching")
        let before = owner.readyForSignIn
        await old.switchFinished(opened: false)
        XCTAssertEqual(owner.readyForSignIn, before + 1, "the owner says the attempt is back at sign-in")

        replacement.claim(serverURL: server)
        await replacement.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(replacement.state, .offer(name: "Alex"))
        XCTAssertEqual(api.previews.count, 2, "the old screen didn't preview again")
    }

    /// Finding 4: the account that opened must be the one the code is for:
    /// same name as the preview, same local account and server. A renamed
    /// saved account whose old name now belongs to someone else doesn't
    /// count, and the code stays for Continue.
    func testASwitchToAnotherAccountThanTheCodesIsNotConfirmed() async {
        let cases: [(SetupCodeSignInModel.SwitchedSession?, Bool)] = [
            (.init(username: "alex", localAccountId: "a", serverId: "registry-1"), true),
            (.init(username: "sam", localAccountId: "a", serverId: "registry-1"), false),
            (.init(username: "Alex", localAccountId: "b", serverId: "registry-1"), false),
            (.init(username: "Alex", localAccountId: "a", serverId: "registry-2"), false),
            (nil, false),
        ]
        for (session, expected) in cases {
            let owner = owner()
            _ = await linkToSignIn(owner)
            let model = SetupCodeSignInModel(api: API(), attempts: owner, savedAccount: { _ in ("a", "registry-1") },
                                             sessionCheck: { session }, now: { [unowned self] in clock })
            await model.load(serverURL: server, serverId: "server-1")
            let confirmed = await model.switchFinished(opened: true)
            XCTAssertEqual(confirmed, expected, String(describing: session))
            XCTAssertEqual(owner.current == nil, expected, String(describing: session))
            if !expected { XCTAssertEqual(model.state, .offer(name: "Alex")) }
        }
    }

    /// The server's shorter expiry, from the preview, still holds after a
    /// failed switch offers Continue.
    func testTheServersShorterExpirySurvivesAFailedSwitch() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        api.preview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 5))
        let model = signIn(owner, api) { _ in ("a", "registry-1") }
        await model.load(serverURL: server, serverId: "server-1")
        await model.switchFinished(opened: false)
        XCTAssertEqual(model.state, .offer(name: "Alex"))
        clock.addTimeInterval(10)
        let signedIn = await model.continueSignIn()
        XCTAssertFalse(signedIn)
        XCTAssertTrue(api.redeems.isEmpty, "not sent past the server's expiry")
    }

    /// "Switch tried" is saved with the attempt, so a relaunch doesn't
    /// switch again.
    func testATriedSwitchSurvivesARelaunch() async {
        let owner = owner()
        let id = await linkToSignIn(owner)
        XCTAssertTrue(owner.beginSwitch(id: id))
        XCTAssertEqual(self.owner().current?.triedSwitch, true)
    }

    /// The sign-in screen's scanner wants a setup code: a QR code holding
    /// only an address is refused in place, with the camera still open.
    func testTheSignInScannerRefusesAnAddressOnlyCode() {
        let addressOnly = SetupInput.server(address: server, appCode: nil)
        let withCode = SetupInput.server(address: server, appCode: code)
        XCTAssertFalse(SetupCodeScannerSheet.accepts(addressOnly, requiresCode: true))
        XCTAssertTrue(SetupCodeScannerSheet.accepts(withCode, requiresCode: true))
        XCTAssertTrue(SetupCodeScannerSheet.accepts(addressOnly, requiresCode: false), "setup's scanner takes an address")
        XCTAssertFalse(SetupCodeScannerSheet.accepts(.notSilo, requiresCode: false))
    }

    /// A newer link for the same server while "Continue as test" shows:
    /// SwiftUI can keep the same sign-in screen through setup's quick
    /// round trip. That screen must switch to the newer attempt and preview
    /// its code, and the older code must not sign in.
    func testASignInScreenStillShowingSwitchesToANewerAttempt() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let api = API()
        let model = signIn(owner, api)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Alex"))

        // Link B arrives, setup connects it, and it reaches sign-in.
        api.preview = .success(APIv2SetupCodePreview(accountName: "Sam", expiresIn: 600))
        let newer = await linkToSignIn(owner, code: otherCode)
        model.claim(serverURL: server)
        XCTAssertEqual(model.attemptID, newer)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Sam"))
        let signedIn = await model.continueSignIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(api.redeems, [otherCode], "the newer code, never the older")
    }

    // MARK: A late answer for an attempt the screen has left

    /// Holds the preview or redeem of one code until released, then answers
    /// with what the test set; answers others at once. Names by code.
    private final class GatedAPI: SetupCodeSignInAPI, @unchecked Sendable {
        var held: String?
        var gate: AsyncStream<Void>?
        var heldPreview: Result<APIv2SetupCodePreview, Error> = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
        var heldRedeem: Error?
        var names: [String: String] = [:]
        var redeems: [String] = []
        var holdsRedeem = false
        func setupCodeCapability() async throws -> APIv2SetupCodeCapability {
            APIv2SetupCodeCapability(setupCodeSignIn: true, setupCodes: true, serverId: "server-1")
        }
        func previewSetupCode(_ code: String, redeem: SetupCodeRedeem) async throws -> APIv2SetupCodePreview {
            if code == held, !holdsRedeem, let gate {
                for await _ in gate { break }
                return try heldPreview.get()
            }
            return APIv2SetupCodePreview(accountName: names[code] ?? "Someone", expiresIn: 600)
        }
        func redeemSetupCode(_ code: String, using method: SetupCodeRedeem) async throws {
            if code == held, holdsRedeem, let gate {
                for await _ in gate { break }
                if let heldRedeem { throw heldRedeem }
            }
            redeems.append(code)
        }
    }

    private enum Late { case success, refusal, networkError }

    /// Attempt A's preview is held; B arrives on the same screen and is
    /// offered; then A answers late. The screen stays on B, names only B,
    /// and B's attempt isn't ended by A's answer.
    func testALatePreviewForAnAttemptTheScreenLeftChangesNothing() async {
        for late in [Late.success, .refusal, .networkError] {
            let owner = owner()
            let api = GatedAPI()
            api.names = [otherCode: "Sam"]
            api.held = code
            let (gate, release) = AsyncStream<Void>.makeStream()
            api.gate = gate
            switch late {
            case .success: api.heldPreview = .success(APIv2SetupCodePreview(accountName: "Alex", expiresIn: 600))
            case .refusal: api.heldPreview = .failure(SetupCodeError.invalid)
            case .networkError: api.heldPreview = .failure(URLError(.notConnectedToInternet))
            }
            _ = await linkToSignIn(owner)
            let model = SetupCodeSignInModel(api: api, attempts: owner, savedAccount: { name in
                name == "Alex" ? ("a", "registry-1") : nil
            }, now: { [unowned self] in clock })
            let first = Task { await model.load(serverURL: server, serverId: "server-1") }
            while api.gate != nil, model.state != .checking { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(50))

            let newer = await linkToSignIn(owner, code: otherCode)
            model.claim(serverURL: server)
            await model.load(serverURL: server, serverId: "server-1")
            XCTAssertEqual(model.state, .offer(name: "Sam"), "\(late)")

            release.yield()
            release.finish()
            await first.value
            XCTAssertEqual(model.state, .offer(name: "Sam"), "the button names only B: \(late)")
            XCTAssertEqual(model.attemptID, newer, "\(late)")
            XCTAssertEqual(owner.current?.id, newer, "B's attempt isn't ended by A's answer: \(late)")
            XCTAssertNotEqual(owner.current?.stage, .switching, "no switch to A's account: \(late)")
            let signedIn = await model.continueSignIn()
            XCTAssertTrue(signedIn, "\(late)")
            XCTAssertEqual(api.redeems, [otherCode], "\(late)")
        }
    }

    /// A's redeem is held; B arrives and is offered; then A's redeem answers.
    /// A refusal or error doesn't end B or change its offer. A success is a
    /// real session: A's attempt ends, B's stays for setup to open.
    func testALateRedeemForAnAttemptTheScreenLeftLeavesTheNewerOne() async {
        for late in [Late.success, .refusal, .networkError] {
            let owner = owner()
            let api = GatedAPI()
            api.names = [code: "Alex", otherCode: "Sam"]
            api.held = code
            api.holdsRedeem = true
            let (gate, release) = AsyncStream<Void>.makeStream()
            api.gate = gate
            switch late {
            case .success: api.heldRedeem = nil
            case .refusal: api.heldRedeem = SetupCodeError.invalid
            case .networkError: api.heldRedeem = URLError(.notConnectedToInternet)
            }
            let older = await linkToSignIn(owner)
            let model = SetupCodeSignInModel(api: api, attempts: owner, savedAccount: { _ in nil },
                                             now: { [unowned self] in clock })
            await model.load(serverURL: server, serverId: "server-1")
            XCTAssertEqual(model.state, .offer(name: "Alex"))
            let tap = Task { await model.continueSignIn() }
            while !model.isSigningIn { await Task.yield() }

            let newer = await linkToSignIn(owner, code: otherCode)
            XCTAssertNotEqual(older, newer)
            model.claim(serverURL: server)
            await model.load(serverURL: server, serverId: "server-1")
            XCTAssertEqual(model.state, .offer(name: "Sam"), "\(late)")

            release.yield()
            release.finish()
            let signedIn = await tap.value
            XCTAssertEqual(signedIn, late == .success, "\(late)")
            XCTAssertEqual(model.state, .offer(name: "Sam"), "the button names only B: \(late)")
            XCTAssertEqual(owner.current?.id, newer, "B stays: \(late)")
        }
    }

    /// A switch for A that ends after the screen moved to B reports for A
    /// only: B's offer and attempt are untouched.
    func testALateSwitchResultForAnAttemptTheScreenLeftChangesNothing() async {
        let owner = owner()
        _ = await linkToSignIn(owner)
        let (gate, release) = AsyncStream<Void>.makeStream()
        let api = GatedAPI()
        api.names = [code: "Alex", otherCode: "Sam"]
        let model = SetupCodeSignInModel(api: api, attempts: owner, savedAccount: { name in
            name == "Alex" ? ("a", "registry-1") : nil
        }, sessionCheck: {
            for await _ in gate { break }
            return .init(username: "Alex", localAccountId: "a", serverId: "registry-1")
        }, now: { [unowned self] in clock })
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .alreadySignedIn(name: "Alex", accountId: "a", serverId: "registry-1"))
        let switching = Task { await model.switchFinished(opened: true) }
        try? await Task.sleep(for: .milliseconds(50))

        let newer = await linkToSignIn(owner, code: otherCode)
        model.claim(serverURL: server)
        await model.load(serverURL: server, serverId: "server-1")
        XCTAssertEqual(model.state, .offer(name: "Sam"))

        release.yield()
        release.finish()
        _ = await switching.value
        XCTAssertEqual(model.state, .offer(name: "Sam"))
        XCTAssertEqual(owner.current?.id, newer)
    }
}
