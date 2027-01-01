import Foundation
import XCTest
@testable import Silo

/// Two-step sign-in: the code step after the password, and the step before
/// an action that needs a recent code. See silo-server `docs/auth-api.md`.
@MainActor
final class SecondFactorTests: XCTestCase {
    private var stub = APIv2TestStub()
    private var store: TokenStore!
    private var auth: AuthService!
    private var api: APIv2Client!
    private var suite: UserDefaults!

    private let login = "/api/v2/auth/login"
    private let complete = APIv2Client.loginSecondFactorPath
    private let verify = APIv2Client.verifySecondFactorPath
    private let secret = "challenge-secret"

    override func setUp() async throws {
        stub = APIv2TestStub()
        let name = "SecondFactorTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let keychain = SharedKeychain(service: name, accessGroup: nil)
        let store = TokenStore(keychain: keychain, defaults: defaults,
            accounts: AccountStore(keychain: keychain, defaults: defaults))
        await store.switchActiveServer(serverId: "server")
        await store.setServerUrl("https://two-step.example")
        // Someone is signed in already: a refusal must not touch that session.
        try await store.installAccountSession(accessToken: "original", refreshToken: "refresh", accountID: "12")
        let http = HTTPClient(session: stub.makeSession(), tokenStore: store)
        let api = APIv2Client(http: http, tokenStore: store, isUpdateRequired: { false })
        self.store = store
        self.api = api
        self.suite = suite
        auth = AuthService(launchPreferences: ProfileLaunchPreferences(defaults: defaults), apiV2Client: api,
            httpClient: http, tokenStore: store)
        stub.reply(path: APIv2Client.secondFactorCapabilityPath, 200, #"{"sign_in":true,"methods":["totp"]}"#)
        stub.reply(path: login, 403, problem("second_factor_required", 403,
            #","second_factor":{"challenge":"\#(secret)","methods":["push","totp","recovery_code"],"expires_at":"2030-01-01T00:00:00Z"}"#))
    }

    // MARK: - Asking for the step

    /// A server that has no such operation, turns it off, or can't be read
    /// gets the sign-in it always got.
    func testMemberIsSentOnlyWhenTheServerTakesIt() async throws {
        stub.reply(path: login, 200, tokenPair)
        let answers: [(APIv2TestStub.Reply, Bool)] = [
            (.json(200, #"{"sign_in":true}"#), true),
            (.json(200, #"{"sign_in":false}"#), false),
            (.json(404, problem("not_found", 404)), false),
            (.json(500, ""), false),
            (.failure(URLError(.timedOut)), false),
        ]
        for (answer, expected) in answers {
            stub.reply(path: APIv2Client.secondFactorCapabilityPath, answer)
            try await auth.login(username: "laura", password: "password")
            let body = try body(of: login)
            XCTAssertEqual(body["second_factor"] as? Bool, expected ? true : nil)
            XCTAssertEqual(body["username"] as? String, "laura")
        }
    }

    /// The sign-in screen reads the capability ahead, so the password does not
    /// wait for it. An answer from another server is never used.
    func testCapabilityReadAheadIsUsedForItsServerOnly() async throws {
        stub.reply(path: login, 200, tokenPair)
        let readAhead = await auth.secondFactorSupport()
        let support = try XCTUnwrap(readAhead)
        try await auth.login(username: "laura", password: "password", support: support)
        XCTAssertEqual(count(APIv2Client.secondFactorCapabilityPath), 1)
        XCTAssertEqual(try body(of: login)["second_factor"] as? Bool, true)

        stub.reply(path: APIv2Client.secondFactorCapabilityPath, 200, #"{"sign_in":false}"#)
        try await auth.login(username: "laura", password: "password",
            support: SecondFactorSupport(serverURL: "https://other.example", signIn: Task { true }))
        XCTAssertEqual(count(APIv2Client.secondFactorCapabilityPath), 2)
        XCTAssertNil(try body(of: login)["second_factor"])
    }

    /// Password sign-in looks turned off to an app that did not say it can take
    /// a code. After an unread capability the app finds out before it says so.
    func testRefusalAfterAnUnreadCapabilityIsCheckedOnce() async throws {
        let off = APIv2TestStub.Reply.json(403, problem("local_login_disabled", 403))
        let unread = APIv2TestStub.Reply.failure(URLError(.timedOut))
        let capability = APIv2Client.secondFactorCapabilityPath

        stub.sequence(path: capability, [unread, .json(200, #"{"sign_in":true}"#)])
        stub.sequence(path: login, [off, .json(200, tokenPair)])
        try await auth.login(username: "laura", password: "password")
        XCTAssertEqual(count(login), 2)
        XCTAssertEqual(try body(of: login)["second_factor"] as? Bool, true)

        // Off for real, and still unread.
        for (second, expected) in [(APIv2TestStub.Reply.json(404, problem("not_found", 404)), true), (unread, false)] {
            let before = count(login)
            stub.sequence(path: capability, [unread, second])
            stub.sequence(path: login, [off])
            let model = signInModel()
            let signedIn = await model.login(router: AppRouter())
            XCTAssertFalse(signedIn)
            XCTAssertEqual(count(login), before + 1)
            let turnedOff = LoginViewModel.message(for: APIv2Error.problem(APIv2Problem(
                type: "problems/local_login_disabled", title: "t", status: 403, detail: "d", instance: nil, errors: nil)))
            XCTAssertEqual(model.error?.message == turnedOff, expected)
        }
    }

    func testOnlyUnknownMethodsSaysTheAppCannotAsk() async throws {
        stub.reply(path: login, 403, problem("second_factor_required", 403,
            #","second_factor":{"challenge":"c","methods":["push"]}"#))
        let model = signInModel()
        let signedIn = await model.login(router: AppRouter())
        XCTAssertFalse(signedIn)
        XCTAssertNil(model.secondFactor)
        XCTAssertEqual(model.error?.message, AppLanguage.string(.signInTwoStepNoMethod))
    }

    func testUnavailableSecondFactorIsNamed() async {
        stub.reply(path: login, 403, problem("second_factor_unavailable", 403))
        let model = signInModel()
        _ = await model.login(router: AppRouter())
        XCTAssertEqual(model.error?.message, AppLanguage.string(.errorSecondFactorUnavailable))
    }

    /// The form, and a browser sign-in that starts by itself after it, never
    /// wait for the capability. A quick sign-in joins the running read, and
    /// waits for it a second at most.
    func testASlowCapabilityHoldsNothingUp() async throws {
        let capability = APIv2Client.secondFactorCapabilityPath
        stub.reply(path: login, 200, tokenPair)
        for answers in [true, false] {
            let before = count(capability)
            stub.hold(path: capability)
            let model = signInModel()
            var hasOptions = false
            let options = Task { await model.loadSignInOptions(); hasOptions = true }
            await expectEventually("the options", timeout: .seconds(3)) { hasOptions }
            guard hasOptions else { stub.release(); return await options.value }
            await stub.waitUntilHeld()
            if answers {
                let releasing = Task { try? await Task.sleep(for: .milliseconds(200)); self.stub.release() }
                defer { releasing.cancel() }
                try await signIn(with: model)
                XCTAssertEqual(try body(of: login)["second_factor"] as? Bool, true)
            } else {
                let began = ContinuousClock.now
                try await signIn(with: model)
                XCTAssertLessThan(began.duration(to: .now), .seconds(3))
                XCTAssertNil(try body(of: login)["second_factor"])
                stub.release()
            }
            XCTAssertEqual(count(capability), before + 1, "one read serves both")
        }
    }

    /// The password form went away before the server asked for a code, or while
    /// the app found out why the password was refused: one sign-in was sent,
    /// and no code is asked.
    func testLeavingThePasswordFormStopsTheSignIn() async throws {
        let capability = APIv2Client.secondFactorCapabilityPath
        for asksForCode in [true, false] {
            let before = count(login), readsBefore = count(capability)
            if !asksForCode {
                stub.sequence(path: capability, [.failure(URLError(.timedOut))])
                stub.sequence(path: login, [.json(403, problem("local_login_disabled", 403))])
            }
            stub.hold(path: login)
            let model = signInModel()
            var signedIn: Bool?
            let signIn = Task { signedIn = await model.login(router: AppRouter()) }
            await stub.waitUntilHeld()
            model.leavePasswordSignIn()
            stub.release()
            await expectEventually("the sign-in ends") { signedIn != nil || model.secondFactor != nil }
            XCTAssertNil(model.secondFactor)
            model.secondFactor?.leave()
            await signIn.value
            XCTAssertEqual(signedIn, false)
            XCTAssertNil(model.error)
            XCTAssertEqual(model.password, "")
            XCTAssertEqual(count(login), before + 1)
            XCTAssertEqual(count(capability), readsBefore + (asksForCode ? 1 : 2))
        }
    }

    /// The server could not be reached to ask why it refused the password.
    func testAnUnreadCapabilityIsExplainedInWords() async throws {
        stub.reply(path: APIv2Client.secondFactorCapabilityPath, .failure(URLError(.cannotConnectToHost)))
        stub.reply(path: login, 403, problem("local_login_disabled", 403))
        let model = signInModel()
        _ = await model.login(router: AppRouter())
        XCTAssertEqual(model.error?.message, AppLanguage.string(.notReadyUnreachable))
    }

    /// The problem still says what is wrong when its `second_factor` makes no
    /// sense, and whoever is signed in stays signed in.
    func testMalformedChallengeKeepsTheProblemAndTheSession() async throws {
        for member in [#""text""#, "null", "[]", #"{"challenge":7,"methods":"totp"}"#, #"{"challenge":"","methods":["totp"]}"#] {
            stub.reply(path: login, 403, problem("second_factor_required", 403, #","second_factor":\#(member)"#))
            let model = signInModel()
            let signedIn = await model.login(router: AppRouter())
            XCTAssertFalse(signedIn)
            XCTAssertNil(model.secondFactor)
            XCTAssertEqual(model.error?.message, AppLanguage.string(.signInErrorCantSignIn), member)
            let access = await store.getAccessToken()
            XCTAssertEqual(access, "original")
        }
        stub.reply(path: verify, 403, problem("second_factor_unavailable", 403, #","second_factor":"text""#))
        let account = await store.refreshAccountIdentity()
        do {
            try await api.verifySecondFactor(SecondFactorAnswer(method: .totp, code: "1"), expectedAccount: XCTUnwrap(account))
            XCTFail("403 passed")
        } catch {
            XCTAssertEqual(SecondFactorError.message(for: error), AppLanguage.string(.errorSecondFactorUnavailable))
        }
        let access = await store.getAccessToken()
        XCTAssertEqual(access, "original")
    }

    // MARK: - Answers

    /// Back on the password form, a VoiceOver user hears why.
    func testAnEndedChallengeIsAnnounced() async throws {
        stub.reply(path: complete, 401, problem("challenge_invalid", 401))
        let model = signInModel()
        var announced: [String] = []
        model.announce = { announced.append($0) }
        let signIn = Task { await model.login(router: AppRouter()) }
        let step = try await step(of: model)
        step.enter("123456")
        step.submit()
        _ = await signIn.value
        XCTAssertEqual(announced, [AppLanguage.string(.signInTwoStepStartAgain)])
    }

    /// The sign-in screen was replaced while the note about the used recovery
    /// code was up: the sign-in ends, and does not pull the app back.
    func testLeavingTheRecoveryCodeNoteEndsTheSignIn() async throws {
        stub.reply(path: complete, 200, tokenPair)
        let router = AppRouter()
        let model = signInModel()
        var signedIn: Bool?
        let signIn = Task { signedIn = await model.login(router: router) }
        let step = try await step(of: model)
        step.switchMethod()
        step.enter("abcd-EFGH")
        step.submit()
        await expectEventually("the note") { model.showsRecoveryCodeUsed }
        router.authState = .needsServerSetup
        model.leavePasswordSignIn()
        await expectEventually("the sign-in ends") { signedIn != nil }
        XCTAssertEqual(signedIn, true)
        XCTAssertFalse(model.showsRecoveryCodeUsed, "the form comes back without the note")
        XCTAssertEqual(router.authState, .needsServerSetup)
        model.acknowledgeRecoveryCode()
        await signIn.value
    }

    /// The person left while the session was being saved, too late to stop it:
    /// the sign-in ends all the same, and the form comes back without the note.
    func testLeavingWhileTheSessionIsSavedEndsTheSignIn() async throws {
        stub.reply(path: complete, 200, tokenPair)
        stub.hold(path: complete)
        let router = AppRouter()
        let model = signInModel()
        var signedIn: Bool?
        let signIn = Task { signedIn = await model.login(router: router) }
        let step = try await step(of: model)
        step.switchMethod()
        step.enter("abcd-EFGH")
        step.submit()
        await stub.waitUntilHeld()
        // Saving the account writes to its defaults, off the main thread.
        var wasOpen: Bool?
        let saving = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: suite,
                                                            queue: nil) { _ in
            guard !Thread.isMainThread else { return }
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    guard wasOpen == nil else { return }
                    router.authState = .needsServerSetup
                    model.leavePasswordSignIn()
                    wasOpen = step.isOpen
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(saving) }
        stub.release()
        await expectEventually("the sign-in ends") { signedIn != nil }
        XCTAssertEqual(wasOpen, true, "too late to leave the step")
        XCTAssertEqual(signedIn, true)
        XCTAssertFalse(model.showsRecoveryCodeUsed)
        XCTAssertEqual(router.authState, .needsServerSetup)
        let access = await store.getAccessToken()
        XCTAssertNotEqual(access, "original")
        model.acknowledgeRecoveryCode()
        await signIn.value
    }

    /// A wrong code stays on the step. An ended challenge goes back to the
    /// password with the username kept. Neither refreshes or ends the
    /// session that was there, and nothing carries its bearer.
    func testWrongCodeStaysAndEndedChallengeStartsAgain() async throws {
        let model = signInModel()
        let signIn = Task { await model.login(router: AppRouter()) }
        let step = try await step(of: model)
        XCTAssertEqual(step.methods, [.totp, .recoveryCode])

        stub.reply(path: complete, 422, wrongCode)
        step.enter("123 456 ")
        step.submit()
        await expectEventually("step settles") { !step.isChecking }
        XCTAssertEqual(step.error?.message, AppLanguage.string(.signInTwoStepTotpWrong))
        XCTAssertEqual(step.code, "")
        XCTAssertNotNil(model.secondFactor)
        let sent = try body(of: complete)
        XCTAssertEqual(sent as? [String: String], ["challenge": secret, "method": "totp", "code": "123456"])
        XCTAssertNil(stub.requests.last?.header("authorization"))

        stub.reply(path: complete, 401, problem("challenge_invalid", 401))
        step.enter("654321")
        step.submit()
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn)
        XCTAssertNil(model.secondFactor)
        XCTAssertEqual(model.error?.message, AppLanguage.string(.signInTwoStepStartAgain))
        XCTAssertEqual(model.username, "laura")
        XCTAssertEqual(model.password, "")
        XCTAssertFalse(stub.requestedPaths.contains { $0.hasSuffix("/auth/refresh") })
        let access = await store.getAccessToken()
        XCTAssertEqual(access, "original")
    }

    /// A lost answer is never sent again by itself. The next press sends one
    /// more, and its session is installed as a password sign-in's is.
    func testLostAnswerStaysAndTheNextTrySignsIn() async throws {
        stub.sequence(path: complete, [.failure(URLError(.networkConnectionLost)), .json(200, tokenPair)])
        let model = signInModel()
        let signIn = Task { await model.login(router: AppRouter()) }
        let step = try await step(of: model)
        step.enter("123456")
        step.submit()
        await expectEventually("step settles") { !step.isChecking }
        XCTAssertEqual(step.error?.message, AppLanguage.string(.signInTwoStepUnreachable))
        XCTAssertEqual(step.code, "123456")
        XCTAssertEqual(count(complete), 1)

        step.submit()
        let signedIn = await signIn.value
        XCTAssertTrue(signedIn)
        XCTAssertEqual(count(complete), 2)
        let account = await store.captureDurableAccountAuth()
        XCTAssertEqual(account?.accountID, "34")
    }

    func testRecoveryCodeIsSentAsTypedAndSaidToBeUsedUpOnce() async throws {
        stub.reply(path: complete, 200, tokenPair)
        let router = AppRouter()
        let before = router.authState
        let model = signInModel()
        let signIn = Task { await model.login(router: router) }
        let step = try await step(of: model)
        step.enter("123")
        step.switchMethod()
        XCTAssertEqual(step.code, "")
        step.enter(" abcd-EFGH ")
        step.submit()
        await expectEventually("step settles") { model.showsRecoveryCodeUsed }
        XCTAssertEqual(try body(of: complete)["code"] as? String, "abcd-EFGH")
        XCTAssertEqual(router.authState, before, "the note stays until it is read")
        model.acknowledgeRecoveryCode()
        let signedIn = await signIn.value
        XCTAssertTrue(signedIn)
        XCTAssertNotEqual(router.authState, before)
    }

    func testTooManyTriesSaysWhen() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_030)
        let time = Date(timeIntervalSinceReferenceDate: 800_000_640)
            .formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLanguage.formattingLocale))
        var retryAfter: TimeInterval? = 600
        let step = SecondFactorStep(methods: [.totp, .recoveryCode], now: { now }) { _, _ in
            throw SecondFactorError.tooManyTries(retryAfter: retryAfter)
        }
        step.enter("123456")
        step.submit()
        await expectEventually("step settles") { !step.isChecking }
        XCTAssertEqual(step.error?.message, AppLanguage.string(.signInTwoStepTooMany(time)) + " "
            + AppLanguage.string(.signInTwoStepRecoveryMayWork))

        retryAfter = nil
        step.switchMethod()
        step.enter("abcd")
        step.submit()
        await expectEventually("step settles") { !step.isChecking }
        XCTAssertEqual(step.error?.message, AppLanguage.string(.signInTwoStepTooManyLater))
        step.leave()
    }

    func testRetryAfterIsReadFromTheAnswer() async throws {
        stub.reply(path: verify, .json(429, problem("rate_limited", 429), headers: ["Retry-After": "90"]))
        let account = await store.refreshAccountIdentity()
        do {
            try await api.verifySecondFactor(SecondFactorAnswer(method: .totp, code: "1"), expectedAccount: XCTUnwrap(account))
            XCTFail("429 passed")
        } catch let error as SecondFactorError {
            XCTAssertEqual(error, .tooManyTries(retryAfter: 90))
        }
    }

    // MARK: - A phone approves meanwhile (TV)

    private let poll = "/api/v2/auth/device/poll"
    private let pending = #"{"status":"pending","poll_after":1,"opened":false,"profile_id":"","profile_token":"","temporary":false}"#

    private func deviceFixture(_ name: String) -> String {
        APIv2FixtureTestSupport.text(named: name, bundleClass: SecondFactorTests.self)
    }

    /// The TV's sign-in screen: a code for phones is up, and the password is
    /// being sent as `TVLoginView` sends it.
    private func signInOnTV(_ model: LoginViewModel) async throws -> (QRLoginViewModel, Task<Bool, Never>) {
        stub.reply(path: "/api/v2/auth/device/capability", 200, deviceFixture("get_device_login_capability_ok"))
        stub.reply(path: "/api/v2/auth/device/start", 201, deviceFixture("start_device_login_ok"))
        stub.reply(path: "/api/v2/auth/device/cancel", 200, deviceFixture("cancel_device_login_ok"))
        stub.reply(path: poll, 200, pending)
        var timing = QRLoginViewModel.Timing.standard
        timing.minimumPoll = 0.05
        let phone = QRLoginViewModel(auth: auth, tokenStore: store, timing: timing,
            sleeper: { try? await Task.sleep(for: .milliseconds(Int64(max(0, $0) * 10))) },
            devices: PairingDeviceAPI(session: stub.makeSession()))
        addTeardownBlock { @MainActor in phone.stop() }
        await phone.begin(deviceName: "TV", devicePlatform: "tvos")
        await expectEventually("a code for phones") { phone.status == .waiting }
        let signIn = Task {
            guard await phone.suspendForPasswordSignIn() else { return false }
            let succeeded = await model.login(router: AppRouter(), phone: phone)
            phone.finishPasswordSignIn(succeeded: succeeded)
            return succeeded
        }
        return (phone, signIn)
    }

    /// While the person looks for a code, a phone can sign the TV in: the step
    /// closes, and neither the code typed so far nor the password is sent.
    func testAPhonesApprovalEndsTheCodeStep() async throws {
        let model = signInModel()
        let (phone, signIn) = try await signInOnTV(model)
        let step = try await step(of: model)
        step.enter("123456")
        let polls = count(poll)
        await expectEventually("polling goes on") { self.count(self.poll) > polls + 1 }
        let offered = await phone.codeForNearbyApproval()
        XCTAssertNotNil(offered)

        stub.reply(path: poll, 200, deviceFixture("poll_device_login_ok"))
        await expectEventually("the step closes") { !step.isOpen }
        step.leave()
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn, "the phone signed in, not the password")
        XCTAssertEqual(phone.status, .approved(account: "laura"))
        XCTAssertFalse(step.isOpen)
        XCTAssertEqual(step.code, "")
        XCTAssertNil(model.secondFactor)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.password, "")
        step.submit()
        XCTAssertEqual(count(complete), 0)
        XCTAssertEqual(count(login), 1)
    }

    /// The code is pressed while the poll that brings the approval is on its
    /// way: the approval signs in, and the code is not sent.
    func testACodePressedAsThePhoneApprovesIsNotSent() async throws {
        stub.reply(path: complete, 200, tokenPair)
        let model = signInModel()
        let (phone, signIn) = try await signInOnTV(model)
        let step = try await step(of: model)
        stub.reply(path: poll, 200, deviceFixture("poll_device_login_ok"))
        stub.hold(path: poll)
        await stub.waitUntilHeld()
        step.enter("123456")
        step.submit()
        XCTAssertTrue(step.isChecking)
        stub.release()
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn)
        XCTAssertEqual(phone.status, .approved(account: "laura"))
        XCTAssertFalse(step.isOpen)
        XCTAssertEqual(count(complete), 0)
    }

    /// The phone approves while a code is checked. The code decides first: no
    /// poll collects the approval meanwhile. A right one signs in and withdraws
    /// the phone's request; after a wrong one the approval signs in.
    func testAnApprovalWaitsForTheCodeBeingChecked() async throws {
        for right in [true, false] {
            stub.reply(path: complete, right ? 200 : 422, right ? tokenPair : wrongCode)
            let model = signInModel()
            let (phone, signIn) = try await signInOnTV(model)
            let step = try await step(of: model)
            stub.hold(path: complete)
            step.enter("123456")
            step.submit()
            await stub.waitUntilHeld()
            let polls = count(poll)
            stub.reply(path: poll, 200, deviceFixture("poll_device_login_ok"))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(count(poll), polls)
            XCTAssertFalse(phone.isPolling)
            stub.release()

            let signedIn = await signIn.value
            XCTAssertEqual(signedIn, right)
            let access = await store.getAccessToken()
            if right {
                XCTAssertEqual(access, "replacement")
                XCTAssertNil(phone.session)
                XCTAssertEqual(count(poll), polls)
                await expectEventually("the request is withdrawn") { self.count("/api/v2/auth/device/cancel") == 1 }
            } else {
                XCTAssertEqual(phone.status, .approved(account: "laura"))
                XCTAssertNotEqual(access, "replacement")
                XCTAssertNil(model.error)
            }
        }
    }

    /// Going back while the code waits for the last poll sends nothing, and
    /// the code for phones stays alive.
    func testLeavingTheStepKeepsTheCodeForPhones() async throws {
        let model = signInModel()
        let (phone, signIn) = try await signInOnTV(model)
        let step = try await step(of: model)
        stub.hold(path: poll)
        await stub.waitUntilHeld()
        step.enter("123456")
        step.submit()
        step.leave()
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn)
        stub.release()
        let polls = count(poll)
        await expectEventually("polling goes on") { self.count(self.poll) > polls + 1 }
        XCTAssertEqual(phone.status, .waiting)
        XCTAssertEqual(count(complete), 0)
    }

    /// The app leaves the sign-in screen while a password is typed or its code
    /// step is open: both are cleared, and nothing is sent.
    func testLeavingTheTVsSignInScreenClearsWhatWasTyped() async throws {
        let typed = signInModel()
        typed.leaveSignInScreen()
        XCTAssertEqual(typed.password, "")

        let model = signInModel()
        let (phone, signIn) = try await signInOnTV(model)
        let step = try await step(of: model)
        step.enter("123456")
        // As the screen does when it goes away.
        model.leaveSignInScreen()
        phone.stop()
        XCTAssertEqual(step.code, "")
        XCTAssertEqual(model.password, "")
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn)
        XCTAssertNil(model.secondFactor)
        XCTAssertEqual(count(complete), 0)
        // The password sign-in ends after the screen is gone: that must not
        // ask for a new code or poll again, nor may the app coming back.
        XCTAssertFalse(phone.isPolling)
        // A poll sent just before leaving may still be on its way.
        try await Task.sleep(for: .milliseconds(200))
        let polls = count(poll)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(count(poll), polls)
        XCTAssertEqual(count("/api/v2/auth/device/start"), 1)
        phone.setActive(false)
        phone.setActive(true)
        XCTAssertFalse(phone.isPolling)
        XCTAssertNil(phone.session)
    }

    // MARK: - Leaving and pressing twice

    /// The server accepted the code after the person went back: nobody is
    /// signed in, and the form shows no error.
    func testAnswerAfterLeavingSignsNobodyIn() async throws {
        stub.reply(path: complete, 200, tokenPair)
        stub.hold(path: complete)
        let model = signInModel()
        let signIn = Task { await model.login(router: AppRouter()) }
        let step = try await step(of: model)
        step.enter("123456")
        step.submit()
        step.submit()
        await stub.waitUntilHeld()
        step.leave()
        stub.release()
        let signedIn = await signIn.value
        XCTAssertFalse(signedIn)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.password, "")
        XCTAssertEqual(count(complete), 1, "a second press sends nothing")
        let access = await store.getAccessToken()
        XCTAssertEqual(access, "original")
    }

    /// The same when the answer had already arrived as the person left.
    func testAcceptedCodeIsDroppedWhenThePersonLeft() async throws {
        stub.reply(path: complete, 200, tokenPair)
        let account = await store.refreshAccountIdentity()
        let pending = PendingSecondFactor(challenge: secret, methods: [.totp], expectedAccount: try XCTUnwrap(account))
        do {
            try await auth.completeSecondFactor(pending, answer: SecondFactorAnswer(method: .totp, code: "123456"),
                mayInstall: { false })
            XCTFail("installed after leaving")
        } catch is CancellationError {}
        let access = await store.getAccessToken()
        XCTAssertEqual(access, "original")
    }

    // MARK: - Privacy

    func testChallengeAndCodeAreNeverPrinted() async throws {
        let body = Data(problem("second_factor_required", 403, #","second_factor":{"challenge":"\#(secret)","methods":["totp"]}"#).utf8)
        let decoded = try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: body)
        XCTAssertEqual(decoded.secondFactor?.challenge, secret)
        let account = await store.refreshAccountIdentity()
        let values: [Any] = [
            APIv2Error.problem(decoded), HTTPError.http(statusCode: 403, body: String(decoding: body, as: UTF8.self)),
            PendingSecondFactor(challenge: secret, methods: [.totp], expectedAccount: try XCTUnwrap(account)),
            SecondFactorAnswer(method: .recoveryCode, code: secret),
        ]
        for value in values {
            XCTAssertFalse("\(value)".contains(secret), "\(type(of: value))")
            guard !(value is HTTPError) else { continue }
            XCTAssertFalse(String(reflecting: value).contains(secret), "\(type(of: value))")
            var dumped = ""
            dump(value, to: &dumped)
            XCTAssertFalse(dumped.contains(secret), "\(type(of: value))")
        }
    }

    // MARK: - Before an action

    /// One code, one repeat. When the server still refuses, that is the
    /// answer: the step does not come back.
    func testActionIsRepeatedOnceAfterTheCode() async throws {
        stub.reply(path: verify, 200, #"{"second_factor_at":"2030-01-01T00:00:00Z","fresh_until":"2030-01-01T00:10:00Z"}"#)
        for refusals in [1, 2] {
            var sent = 0, steps = 0
            do {
                try await guarded(steps: { steps += 1 }) {
                    sent += 1
                    if sent <= refusals { throw self.stale }
                }
                XCTAssertEqual(refusals, 1)
            } catch APIv2Error.problem(let problem) {
                XCTAssertEqual(refusals, 2)
                XCTAssertEqual(problem.identifier, "recent_second_factor_required")
            }
            XCTAssertEqual(sent, 2)
            XCTAssertEqual(steps, 1)
        }
        XCTAssertEqual(stub.requests.last?.header("authorization"), "Bearer original")
        XCTAssertEqual(try body(of: verify) as? [String: String], ["method": "totp", "code": "123456"])
    }

    func testClosingTheStepSendsNothing() async throws {
        var sent = 0
        do {
            try await guarded(leaves: true) { sent += 1; throw self.stale }
            XCTFail("a closed step passed")
        } catch SecondFactorError.canceled {}
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(count(verify), 0)
    }

    /// The step names whose code it wants. When what it was for ends, it closes
    /// and a code accepted at that moment approves nothing.
    func testStepClosesWhenItsActionIsGone() async throws {
        for accepted in [false, true] {
            var shown: SecondFactorStep?
            var sent = 0
            let ended = StubURLProtocol.Gate()
            let guarding = SecondFactorGuard { step in
                shown = step
                if accepted { step.enter("123456"); step.submit() }
                await ended.open()
                return await step.result()
            }
            do {
                try await guarding.run(for: SecondFactorOwner(), subject: "laura · Home", until: { await ended.wait() }, verify: { _ in
                    try await Task.sleep(for: .seconds(60))
                }) { sent += 1; throw self.stale }
                XCTFail("passed without its action")
            } catch SecondFactorError.superseded {}
            XCTAssertEqual(shown?.subject, "laura · Home")
            XCTAssertEqual(shown?.code, "")
            XCTAssertEqual(sent, 1)
        }
    }

    /// Two-step sign-in was turned off meanwhile: the action needs no code.
    func testActionGoesOnWhenTheAccountNeedsNoStep() async throws {
        stub.reply(path: verify, 409, problem("conflict", 409))
        var sent = 0
        try await guarded { sent += 1; if sent == 1 { throw self.stale } }
        XCTAssertEqual(sent, 2)
    }

    /// A 401 to the code is the action's failure. It must not refresh or end
    /// the session.
    func testRefusedSessionEndsTheStepWithoutRefresh() async throws {
        stub.reply(path: verify, 401, problem("invalid_token", 401))
        do {
            try await guarded { throw self.stale }
            XCTFail("a refused session passed")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 401)
        }
        XCTAssertEqual(stub.requestedPaths, [verify])
        let access = await store.getAccessToken()
        XCTAssertEqual(access, "original")
    }

    /// Closing the step leaves the connection alone and says so neutrally.
    func testClosingTheStepKeepsTheConnectedSignIn() async throws {
        let path = "/api/v2/account/identities/7"
        stub.reply(path: path, 403, problem("recent_second_factor_required", 403, #","second_factor":{"methods":["totp"]}"#))
        let model = AccountSignInModel(api: api, tokenStore: store, secondFactor: SecondFactorGuard { step in
            step.leave()
            return await step.result()
        }, link: { _, _, _ in })
        let disconnected = await model.disconnect(identity)
        XCTAssertFalse(disconnected)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.note, AppLanguage.string(.signInTwoStepFreshCanceled))
        XCTAssertEqual(stub.requestedPaths, [path])
    }

    /// The screen went away before the server's first answer, or while the
    /// step was up: no step opens, a code that arrives is not checked and the
    /// action is not sent again.
    func testLeavingTheSettingsScreenEndsWhatItStarted() async throws {
        let path = "/api/v2/account/identities/7"
        stub.reply(path: path, 403, problem("recent_second_factor_required", 403, #","second_factor":{"methods":["totp"]}"#))
        for leavesFirst in [true, false] {
            var steps = 0
            let before = count(path)
            let model = AccountSignInModel(api: api, tokenStore: store, secondFactor: SecondFactorGuard { step in
                steps += 1
                return await step.result()
            }, link: { _, _, _ in })
            if leavesFirst { stub.hold(path: path) }
            let disconnecting = Task { await model.disconnect(self.identity) }
            if leavesFirst {
                await stub.waitUntilHeld()
                model.leave()
                stub.release()
            } else {
                await expectEventually("the step") { steps == 1 }
                model.leave()
            }
            await expectEventually("the action ends") { !model.isBusy }
            disconnecting.cancel()
            let disconnected = await disconnecting.value
            XCTAssertFalse(disconnected)
            XCTAssertEqual(steps, leavesFirst ? 0 : 1)
            XCTAssertNil(model.errorMessage)
            XCTAssertNil(model.note, "nobody closed the step")
            XCTAssertEqual(count(path), before + 1)
            XCTAssertEqual(count(verify), 0)
        }
    }

    /// A step that could not appear is not a code that nobody entered.
    func testAStepThatCannotAppearSaysWhatIsNeeded() async throws {
        let path = "/api/v2/account/identities/7"
        stub.reply(path: path, 403, problem("recent_second_factor_required", 403, #","second_factor":{"methods":["totp"]}"#))
        let model = AccountSignInModel(api: api, tokenStore: store, secondFactor: SecondFactorGuard { _ in .notShown },
            link: { _, _, _ in })
        _ = await model.disconnect(identity)
        XCTAssertNil(model.note)
        XCTAssertEqual(model.errorMessage, AppLanguage.string(.errorRecentSecondFactorRequired))
        XCTAssertEqual(count(path), 1)
    }

    // MARK: - Helpers

    private let identity = APIv2AccountIdentity(id: "7", installationId: "6", providerId: nil, providerName: "Directory",
        username: "laura", email: "", displayName: "", linkedAt: Date())

    private let stale = APIv2Error.recentSecondFactorRequired

    private func guarded(leaves: Bool = false, steps: @escaping @MainActor () -> Void = {},
                         _ action: @MainActor () async throws -> Void) async throws {
        let captured = await store.refreshAccountIdentity()
        let account = try XCTUnwrap(captured)
        let guarding = SecondFactorGuard { step in
            steps()
            if leaves { step.leave() } else { step.enter("123456"); step.submit() }
            return await step.result()
        }
        try await guarding.run(for: SecondFactorOwner(), subject: "laura · Home", verify: { [api] in try await api!.verifySecondFactor($0, expectedAccount: account) }, action)
    }

    private func signIn(with model: LoginViewModel) async throws {
        let signedIn = await model.login(router: AppRouter())
        XCTAssertTrue(signedIn)
    }

    private func signInModel() -> LoginViewModel {
        let model = LoginViewModel(auth: auth)
        model.username = "laura"
        model.password = "password"
        return model
    }

    private func step(of model: LoginViewModel) async throws -> SecondFactorStep {
        await expectEventually("step settles") { model.secondFactor != nil }
        return try XCTUnwrap(model.secondFactor)
    }

    private func count(_ path: String) -> Int { stub.requestedPaths.filter { $0 == path }.count }

    private func body(of path: String) throws -> [String: Any] {
        let request = try XCTUnwrap(stub.requests.last { $0.path == path })
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
    }

    private func problem(_ identifier: String, _ status: Int, _ more: String = "") -> String {
        #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(identifier)","title":"t","status":\#(status),"detail":"d"\#(more)}"#
    }

    private var wrongCode: String {
        problem("validation_failed", 422, #","errors":[{"location":"body.code","code":"invalid","detail":"d"}]"#)
    }

    private let tokenPair = #"{"access_token":"replacement","refresh_token":"new-refresh","expires_in":3600,"user":{"id":"34","username":"laura","email":"l@example.test","role":"user","permissions":[],"download_allowed":true}}"#
}
