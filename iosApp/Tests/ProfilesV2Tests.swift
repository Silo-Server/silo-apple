import Foundation
import XCTest
@testable import Silo

/// The `SiloAPI` profile and user-library calls on `/api/v2`: the wire shape
/// each one sends, the status it accepts, and what the new-profile form
/// reports for each way the `non_retryable` create can fail. Owner fencing
/// for these client methods is covered by `CatalogV2Tests`.
final class ProfilesV2Tests: XCTestCase {
    private var stub = APIv2TestStub()

    override func setUp() {
        super.setUp()
        stub = APIv2TestStub()
    }

    private func api(profileId: String? = nil) async throws -> SiloAPI {
        try await client(profileId: profileId).api
    }

    private func client(profileId: String? = nil) async throws -> (api: SiloAPI, tokens: TokenStore) {
        let name = "ProfilesV2Tests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
            defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test-server")
        await tokens.setServerUrl("https://profiles.example")
        if let profileId { await tokens.setProfileId(profileId) }
        return (SiloAPI(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens), tokenStore: tokens), tokens)
    }

    private func profileJSON(id: String = "p-owner") throws -> String {
        let data = try APIv2FixtureTestSupport.mutatedBody(named: "update_profile_ok", bundleClass: Self.self) {
            $0["id"] = id
        }
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func body(_ request: StubURLProtocol.Request) throws -> [String: Any] {
        try APIv2FixtureTestSupport.jsonObject(XCTUnwrap(request.body))
    }

    private static func problem(_ type: String, status: Int, detail: String, errors: String = "") -> String {
        let extra = errors.isEmpty ? "" : #","errors":\#(errors)"#
        return #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(type)","title":"\#(type)","status":\#(status),"detail":"\#(detail)"\#(extra)}"#
    }

    // MARK: User libraries

    func testLibrariesReadTheV2CollectionAndKeepOnlySupportedTypes() async throws {
        let api = try await api()
        stub.reply(200, """
            {"items":[
              {"id":"1","name":"Movies","type":"movies","sort_order":0},
              {"id":"4","name":"Music","type":"music","sort_order":1},
              {"id":"8","name":"Mixed","type":"mixed","sort_order":2,"poster_url":"/posters/8.jpg"}
            ]}
            """)

        let response = try await api.libraries()

        XCTAssertEqual(response.libraries.map(\.id), [1, 8])
        XCTAssertEqual(response.libraries.map(\.sortOrder), [0, 2])
        XCTAssertEqual(stub.methods, ["GET"])
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/user/libraries"])
    }

    func testLibrariesFailInsteadOfDroppingARowWithANonNumericID() async throws {
        let api = try await api()
        stub.reply(200, #"{"items":[{"id":"lib-a","name":"Movies","type":"movies","sort_order":0}]}"#)
        do {
            _ = try await api.libraries()
            XCTFail("A library the app cannot address must fail the read, not vanish from it")
        } catch APIv2Error.unsupportedCatalogReadValue { }
    }

    func testLibrariesFailOnAnUnexpectedStatus() async throws {
        let api = try await api()
        stub.reply(503, Self.problem("dependency_unavailable", status: 503, detail: "Try later"))
        do {
            _ = try await api.libraries()
            XCTFail("A failed read must throw, never read as an empty list")
        } catch APIv2Error.problem(let problem) {
            XCTAssertEqual(problem.status, 503)
        }
    }

    // MARK: Profiles

    func testListProfilesReadsTheV2Collection() async throws {
        let api = try await api()
        stub.reply(200, #"{"avatar_upload_enabled":true,"items":[\#(try profileJSON())]}"#)

        let profiles = try await api.listProfiles()

        XCTAssertEqual(profiles.map(\.id), ["p-owner"])
        XCTAssertEqual(profiles.first?.avatarEmoji, "preset:farm-cow")
        XCTAssertEqual(profiles.first?.isPrimary, true)
        XCTAssertEqual(stub.methods, ["GET"])
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/profiles"])
    }

    /// The server answers 404 when a request names a deleted profile, so the
    /// list read must not name the active one.
    func testListProfilesDoesNotNameTheActiveProfile() async throws {
        let (api, tokens) = try await client()
        // A profile proof belongs to a signed-in account, so sign in first.
        let signedIn = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        XCTAssertTrue(signedIn)
        addTeardownBlock { _ = await tokens.clearTokens() }
        await tokens.setProfileId("p-deleted")
        let savedProof = await tokens.setProfileToken("proof")
        XCTAssertTrue(savedProof)
        stub.reply(200, #"{"items":[\#(try profileJSON())]}"#)

        let profiles = try await api.listProfiles()

        XCTAssertEqual(profiles.map(\.id), ["p-owner"])
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.header("X-Profile-Id") ?? "", "")
        // On a playback handoff the server declares the bound profile itself
        // and checks this proof.
        XCTAssertEqual(request.header("X-Profile-Token"), "proof")
    }

    func testAvatarCatalogRequestsAppLanguageAtAccountScopeAndKeepsServerOrder() async throws {
        let (api, tokens) = try await client(profileId: "p-owner")
        await tokens.setServerUrl("https://profiles.example/prefix")
        stub.reply(200, """
            {"categories":[
              {"id":"new","label":"Novidades","presets":[
                {"id":"farm-red-tractor","label":"Trator vermelho","url":"/profile-avatars/farm-red-tractor.png"}]},
              {"id":"animals","label":"Animais","presets":[
                {"id":"farm-cow","label":"Vaca","url":"/profile-avatars/farm-cow.png"}]}
            ]}
            """)

        let categories = await api.profileAvatarCatalog(locale: "pt-BR")

        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://profiles.example/prefix/api/v2/profiles/avatar-catalog?locale=pt-BR")
        XCTAssertEqual(request.header("X-Profile-Id") ?? "", "")
        XCTAssertEqual(categories.map(\.label), ["Novidades", "Animais"])
        let preset = try XCTUnwrap(categories.first?.presets.first)
        XCTAssertEqual(preset.label, "Trator vermelho")
        XCTAssertEqual(preset.ref, "preset:farm-red-tractor")
        XCTAssertEqual(ProfileAvatarCatalog.imagePath(for: preset.id), preset.url)
    }

    func testMissingOrUnsafeCatalogFallsBackToLegacyChoices() async throws {
        let api = try await api()
        func catalog(id: String, url: String) -> APIv2TestStub.Reply {
            .json(200, """
                {"categories":[{"id":"new","label":"New","presets":[
                  {"id":"\(id)","label":"Cow","url":"\(url)"}]}]}
                """)
        }

        let replies: [APIv2TestStub.Reply] = [
            .json(404, Self.problem("not_found", status: 404, detail: "No catalog")),
            catalog(id: "farm-cow", url: "https://other.example/profile-avatars/farm-cow.png"),
            catalog(id: "farm-../other", url: "/profile-avatars/farm-../other.png"),
        ]
        for reply in replies {
            stub.reply(reply)
            let categories = await api.profileAvatarCatalog(locale: "en")
            XCTAssertEqual(categories.flatMap(\.presets).count, 40)
            XCTAssertEqual(categories.first?.presets.first?.ref, "preset:farm-cow")
        }
    }

    func testProfileListReportsWhetherTheServerAcceptsRequestsAllowed() async throws {
        let api = try await api()
        stub.reply(200, #"{"items":[\#(try profileJSON())],"requests_allowed_supported":true}"#)
        let supported = try await api.householdProfileList()
        XCTAssertEqual(supported.profiles.map(\.id), ["p-owner"])
        XCTAssertTrue(supported.requestsAllowedSupported)

        // A server that predates the switch omits the member.
        stub.reply(200, #"{"items":[\#(try profileJSON())]}"#)
        let unsupported = try await api.householdProfileList()
        XCTAssertFalse(unsupported.requestsAllowedSupported)
    }

    func testProfileListCarriesTheAccountsProfileLimit() async throws {
        let api = try await api()
        stub.reply(200, #"{"items":[\#(try profileJSON())],"max_profiles":1}"#)
        let capped = try await api.householdProfileList()
        XCTAssertEqual(capped.maxProfiles, 1)

        // A remote-playback handoff, a limit the server could not read and
        // an older server omit the member.
        stub.reply(200, #"{"items":[\#(try profileJSON())]}"#)
        let unknown = try await api.householdProfileList()
        XCTAssertNil(unknown.maxProfiles)
    }

    func testProfileRequestsAllowedDecodesAndIsAbsentOnAnOlderServer() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let blocked = try APIv2FixtureTestSupport.mutatedBody(named: "update_profile_ok", bundleClass: Self.self) {
            $0["requests_allowed"] = false
        }
        XCTAssertEqual(try decoder.decode(APIv2Profile.self, from: blocked).requestsAllowed, false)
        let older = try APIv2FixtureTestSupport.mutatedBody(named: "update_profile_ok", bundleClass: Self.self) {
            $0.removeValue(forKey: "requests_allowed")
        }
        XCTAssertNil(try decoder.decode(APIv2Profile.self, from: older).requestsAllowed)
    }

    func testVerifyPINPostsToTheV2RouteAndReturnsTheProof() async throws {
        let api = try await api()
        stub.reply(200, #"{"valid":true,"profile_token":"pvt_one","expires_at":null}"#)

        let token = try await api.verifyProfileSelection(profileId: "p/2", pin: "1234")

        XCTAssertEqual(token, "pvt_one")
        XCTAssertEqual(stub.methods, ["POST"])
        XCTAssertEqual(stub.requests.first?.url?.absoluteString,
                       "https://profiles.example/api/v2/profiles/p%2F2/verify-pin")
        XCTAssertEqual(try body(XCTUnwrap(stub.requests.first)) as? [String: String], ["pin": "1234"])
    }

    /// Add Profile in the profile menu asks for the open primary profile's
    /// PIN. The proof the server returns for that PIN must replace the stored
    /// one, or a create is still sent with a proof that went stale when the
    /// PIN was set or changed elsewhere.
    func testRenewingTheOpenProfilesProofInstallsTheOneTheServerReturns() async throws {
        let (api, tokens) = try await client()
        await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        let accountValue = await tokens.refreshAccountIdentity()
        let account = try XCTUnwrap(accountValue)
        let opened = await tokens.activateProfile(profileID: "p-owner", profileToken: "pvt_stale", expectedAccount: account)
        XCTAssertTrue(opened)
        let auth = AuthService(tokenStore: tokens)
        let verify: @Sendable (String, String) async throws -> String? = {
            try await api.verifyProfileSelection(profileId: $0, pin: $1)
        }

        stub.reply(200, #"{"valid":true,"profile_token":"pvt_fresh","expires_at":null}"#)
        try await auth.renewOpenProfileProof(profileId: "p-owner", pin: "1234", verify: verify)
        var proof = await tokens.getProfileToken()
        var profileID = await tokens.getProfileId()
        XCTAssertEqual(proof, "pvt_fresh")
        XCTAssertEqual(profileID, "p-owner")

        // A wrong PIN leaves the stored proof alone.
        stub.reply(200, #"{"valid":false,"expires_at":null}"#)
        do {
            try await auth.renewOpenProfileProof(profileId: "p-owner", pin: "0000", verify: verify)
            XCTFail("A PIN the server rejected must throw")
        } catch ProfileTransitionError.incorrectPIN {}
        proof = await tokens.getProfileToken()
        XCTAssertEqual(proof, "pvt_fresh")

        // Another profile's PIN is never checked here: the open profile
        // cannot change, and no request is sent.
        let sent = stub.requests.count
        do {
            try await auth.renewOpenProfileProof(profileId: "p-other", pin: "1234", verify: verify)
            XCTFail("Only the open profile's proof can be renewed")
        } catch ProfileTransitionError.identityChanged {}
        proof = await tokens.getProfileToken()
        profileID = await tokens.getProfileId()
        XCTAssertEqual(stub.requests.count, sent)
        XCTAssertEqual(proof, "pvt_fresh")
        XCTAssertEqual(profileID, "p-owner")
    }

    /// The server's answer to the PIN can arrive after the open profile was
    /// closed (Every Time on a return from the background) or replaced by
    /// another. The late proof must not put the old profile back.
    func testALatePINAnswerCannotReopenAProfileThatWasClosedOrReplaced() async throws {
        for replacement in [nil, "p-other"] as [String?] {
            let (_, tokens) = try await client()
            await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
            let accountValue = await tokens.refreshAccountIdentity()
            let account = try XCTUnwrap(accountValue)
            let opened = await tokens.activateProfile(profileID: "p-owner", profileToken: "pvt_stale", expectedAccount: account)
            XCTAssertTrue(opened)

            do {
                try await AuthService(tokenStore: tokens).renewOpenProfileProof(profileId: "p-owner", pin: "1234") { _, _ in
                    // The open profile changes while the server checks the PIN.
                    if let replacement {
                        _ = await tokens.activateProfile(profileID: replacement, profileToken: "pvt_other", expectedAccount: account)
                    } else {
                        _ = await tokens.deactivateProfile(expectedAccount: account, expectedProfileID: "p-owner")
                    }
                    return "pvt_late"
                }
                XCTFail("A proof for a profile that is no longer open must be refused")
            } catch ProfileTransitionError.identityChanged {}

            let profileID = await tokens.getProfileId()
            let proof = await tokens.getProfileToken()
            XCTAssertEqual(profileID, replacement)
            XCTAssertEqual(proof, replacement == nil ? nil : "pvt_other")
        }
    }

    func testWrongPINIsReportedAsAnIncorrectPINNotAnExpiredSession() async throws {
        let api = try await api()
        stub.reply(200, #"{"valid":false,"expires_at":null}"#)
        do {
            _ = try await api.verifyProfileSelection(profileId: "p-2", pin: "0000")
            XCTFail("A PIN the server rejected must throw")
        } catch ProfileTransitionError.incorrectPIN {
            XCTAssertNil(ErrorState(ProfileTransitionError.incorrectPIN).statusCode)
        }
    }

    func testLockedOutPINReportsTheWaitFromRetryAfter() async throws {
        let api = try await api()
        let lockout = Self.problem("rate_limited", status: 429, detail: "Too many incorrect PINs.")
        for (headers, message) in [
            (["Retry-After": "241"], "Too many incorrect PINs. Try again in 5 minutes."),
            (["Retry-After": "60"], "Too many incorrect PINs. Try again in 1 minute."),
            ([:], "Too many incorrect PINs. Try again later."),
            (["Retry-After": "1e300"], "Too many incorrect PINs. Try again later."),
            (["Retry-After": "inf"], "Too many incorrect PINs. Try again later."),
        ] {
            stub.reply(429, lockout, headers: headers)
            do {
                _ = try await api.verifyProfileSelection(profileId: "p-2", pin: "0000")
                XCTFail("A locked-out profile must throw")
            } catch let error as ProfileTransitionError {
                guard case .pinLockedOut = error else { return XCTFail("\(error)") }
                XCTAssertEqual(error.localizedDescription, message)
            }
        }
    }

    func testProfileWithoutAPINIsSelectedWithoutARequest() async throws {
        let api = try await api()
        let token = try await api.verifyProfileSelection(profileId: "p-2", pin: nil)
        XCTAssertNil(token)
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testCreateProfileSendsStringLibraryIDsAndAccepts201() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(201, try profileJSON(id: "p-new"), headers: ["Location": "/api/v2/profiles/p-new"])

        let created = try await api.createProfile(
            name: "Kid", avatarEmoji: "preset:farm-red-tractor", pin: nil, isChild: true, maxContentRating: "PG",
            libraryRestrictionsEnabled: true, allowedLibraryIds: [3, 12]
        )

        XCTAssertEqual(created.id, "p-new")
        XCTAssertEqual(stub.methods, ["POST"])
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/profiles"])
        let sent = try body(XCTUnwrap(stub.requests.first))
        XCTAssertEqual(sent["avatar"] as? String, "preset:farm-red-tractor")
        XCTAssertEqual(sent["allowed_library_ids"] as? [String], ["3", "12"])
        XCTAssertEqual(sent["max_content_rating"] as? String, "PG")
        XCTAssertEqual(sent["library_restrictions_enabled"] as? Bool, true)
        XCTAssertNil(sent["pin"], "an unset PIN is omitted; create does not accept null")
        XCTAssertNil(sent["requests_allowed"], "an older server rejects the unknown member")
    }

    func testCreateProfileSendsABlockedRequestsSwitch() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(201, try profileJSON(id: "p-new"), headers: ["Location": "/api/v2/profiles/p-new"])

        _ = try await api.createProfile(name: "Kid", avatarEmoji: nil, pin: nil, isChild: true,
            maxContentRating: "PG", requestsAllowed: false)

        XCTAssertEqual(try body(XCTUnwrap(stub.requests.first))["requests_allowed"] as? Bool, false)
    }

    func testCreateProfileRejectsASuccessStatusOtherThan201() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(200, try profileJSON(id: "p-new"))
        do {
            _ = try await api.createProfile(name: "Kid", avatarEmoji: nil, pin: nil, isChild: false)
            XCTFail("Create requires exactly 201")
        } catch APIv2Error.httpStatus(200) { }
    }

    func testUpdateProfilePatchesTheActiveProfileWithClearingNulls() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(200, try profileJSON())
        var update = UpdateProfileBody()
        update.subtitleLanguage = ""
        update.autoSkipIntro = true

        try await api.updateProfile(profileId: "p-owner", body: update)

        XCTAssertEqual(stub.methods, ["PATCH"])
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/profiles/p-owner"])
        let sent = try body(XCTUnwrap(stub.requests.first))
        XCTAssertEqual(Set(sent.keys), ["subtitle_language", "auto_skip_intro"])
        XCTAssertTrue(sent["subtitle_language"] is NSNull)
    }

    // MARK: Create failure outcomes

    func testCreateConflictShowsTheServerReasonAndKeepsTheFormOpen() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(409, Self.problem("conflict", status: 409, detail: "This account has reached its profile limit (5)"))
        let failure = await createFailure(api)
        XCTAssertEqual(failure, CreateProfileFailure(
            title: "Can't Create Profile", message: "This account has reached its profile limit (5)"))
        XCTAssertEqual(stub.requests.count, 1)
    }

    func testCreateValidationFailureShowsTheMemberReason() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(422, Self.problem("validation_failed", status: 422,
            detail: "The request did not pass validation; see errors.",
            errors: #"[{"location":"body.allowed_library_ids","code":"invalid","detail":"unknown library identifier: 9"}]"#))
        let failure = await createFailure(api)
        XCTAssertEqual(failure.message, "unknown library identifier: 9")
        XCTAssertFalse(failure.closesForm)
    }

    func testCreateThatNeverConnectedIsADefiniteFailure() async throws {
        let api = try await api(profileId: "p-owner")
        stub.fail(.cannotConnectToHost)
        let failure = await createFailure(api)
        XCTAssertEqual(failure.title, "Couldn't Create Profile")
        XCTAssertFalse(failure.closesForm)
    }

    /// Sent without an answer: the profile may exist, so the form is closed
    /// to show the refreshed list and the request is not sent again.
    func testUnansweredCreateIsNotResentAndClosesTheForm() async throws {
        let api = try await api(profileId: "p-owner")
        stub.fail(.networkConnectionLost)
        let failure = await createFailure(api)
        XCTAssertEqual(failure.title, "Profile May Have Been Created")
        XCTAssertTrue(failure.closesForm)
        XCTAssertEqual(stub.requests.count, 1)
    }

    /// The owner fence discards a 201 that arrives after the profile changed.
    /// The server has already created the profile, so the form must close
    /// rather than invite a retry, and nothing is re-sent.
    func testCreateAnsweredAfterAnOwnerChangeIsNotResentAndClosesTheForm() async throws {
        let (api, tokens) = try await client(profileId: "p-owner")
        stub.reply(201, try profileJSON(id: "p-new"), headers: ["Location": "/api/v2/profiles/p-new"])
        stub.hold()
        let create = Task { await createFailure(api) }
        await stub.waitUntilHeld()
        await tokens.setProfileId("p-other")
        stub.release()

        let failure = await create.value
        XCTAssertEqual(failure.title, "Profile May Have Been Created")
        XCTAssertTrue(failure.closesForm)
        XCTAssertEqual(stub.requests.count, 1)
    }

    /// A 2xx other than the declared 201 means the server acted: the profile
    /// may exist, so the form closes instead of inviting a duplicate.
    func testCreateAnsweredWithAnUnexpectedSuccessStatusClosesTheForm() {
        let failure = CreateProfileFailure(APIv2Error.httpStatus(200))
        XCTAssertEqual(failure.title, "Profile May Have Been Created")
        XCTAssertTrue(failure.closesForm)
        XCTAssertEqual(MutationDelivery(APIv2Error.httpStatus(204)), .unconfirmed)
        XCTAssertEqual(MutationDelivery(APIv2Error.httpStatus(500)), .definite)
    }

    /// v2 refuses profile writes from non-admins on a demo-mode server with a
    /// 403 `permission_denied` whose detail says so; the form shows it rather
    /// than a generic or session-expired message.
    func testCreateRefusedOnADemoServerShowsTheServerReason() async throws {
        let api = try await api(profileId: "p-owner")
        stub.reply(403, Self.problem("permission_denied", status: 403,
            detail: "This action is not available in demo mode."))
        let failure = await createFailure(api)
        XCTAssertEqual(failure, CreateProfileFailure(
            title: "Can't Create Profile", message: "This action is not available in demo mode."))
        XCTAssertEqual(stub.requests.count, 1)
    }

    private func createFailure(_ api: SiloAPI) async -> CreateProfileFailure {
        do {
            _ = try await api.createProfile(name: "Kid", avatarEmoji: nil, pin: nil, isChild: false)
            XCTFail("Expected the create to fail")
            return CreateProfileFailure(message: "")
        } catch {
            return CreateProfileFailure(error)
        }
    }
}
