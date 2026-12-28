import Foundation
#if os(iOS) || os(tvOS)
import SwiftUI
import UIKit
#endif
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

    private func household(_ api: SiloAPI, target: String = "p-other", modern: Bool = true) async throws -> HouseholdProfileEdit {
        let other = try APIv2FixtureTestSupport.mutatedBody(named: "update_profile_ok", bundleClass: Self.self) {
            $0["id"] = "p-other"
            $0["is_primary"] = false
            $0["avatar_source"] = "upload"
            $0["avatar"] = "upload:existing"
            $0["has_pin"] = true
            $0["max_advisory_age"] = 12
            $0["require_advisory_age"] = true
            $0["max_content_rating"] = "PG"
            $0["requests_allowed"] = false
        }
        let flags = modern ? #","requests_allowed_supported":true,"max_advisory_age_supported":true,"require_advisory_age_supported":true,"avatar_upload_enabled":true"# : ""
        stub.reply(200, """
            {"items":[\(try profileJSON()),\(String(decoding: other, as: UTF8.self))]\(flags)}
            """)
        let auth = await api.captureOrdinaryRequestAuth()
        return try await api.apiV2Client.householdEdit(id: target, manager: XCTUnwrap(auth))
    }

    func testHouseholdRenameUsesPrimaryProofAndPreservesUploadPINAndAccess() async throws {
        let (api, tokens) = try await client()
        _ = await tokens.saveTokens(accessToken: "access", refreshToken: "refresh")
        addTeardownBlock { _ = await tokens.clearTokens() }
        await tokens.setProfileId("p-owner")
        _ = await tokens.setProfileToken("proof")
        let edit = try await household(api)
        var draft = ProfileDraft(profile: edit.profile)
        XCTAssertNil(draft.patch(for: edit))
        draft.name = "  Sam\n"
        stub.reply(200, try profileJSON(id: "p-other"))
        _ = try await api.apiV2Client.saveHouseholdProfile(edit, patch: XCTUnwrap(draft.patch(for: edit)))
        let request = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(stub.methods, ["GET", "PATCH"])
        XCTAssertEqual(request.path, "/api/v2/profiles/p-other")
        XCTAssertEqual(request.header("X-Profile-Id"), "p-owner")
        XCTAssertEqual(request.header("X-Profile-Token"), "proof")
        XCTAssertEqual(try body(request) as? [String: String], ["name": "Sam"])
    }

    func testChildPresetAndItsReversalOnlyChangeTheIntendedFields() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api)
        var draft = ProfileDraft(profile: edit.profile)
        draft.isChild = true
        let child = try XCTUnwrap(draft.patch(for: edit))
        XCTAssertEqual(child.isChild, true)
        XCTAssertEqual(child.libraryRestrictionsEnabled, true)
        XCTAssertEqual(child.allowedLibraryIds, ["3"])

        draft.name = "Sam"
        draft.isChild = false
        var rename = APIv2ProfilePatch()
        rename.name = "Sam"
        XCTAssertEqual(draft.patch(for: edit), rename)
    }

    func testExplicitClearsAndRestrictionsUseTheV2WireForms() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api)
        var draft = ProfileDraft(profile: edit.profile)
        draft.chooseAvatar(nil)
        draft.removePin = true
        draft.access.maxContentRating = ""
        draft.access.maxAdvisoryAge = nil
        draft.access.maxPlaybackQuality = ""
        draft.access.libraryRestrictionsEnabled = true
        draft.access.allowedLibraryIds = [7, 2]
        draft.access.requestsAllowed = true
        let patch = try XCTUnwrap(draft.patch(for: edit))
        let json = try APIv2FixtureTestSupport.jsonObject(JSONEncoder().encode(patch))
        for field in ["avatar", "pin", "max_content_rating", "max_advisory_age", "max_playback_quality"] {
            XCTAssertTrue(json[field] is NSNull, field)
        }
        XCTAssertEqual(json["require_advisory_age"] as? Bool, false)
        XCTAssertEqual(json["requests_allowed"] as? Bool, true)
        XCTAssertEqual(json["library_restrictions_enabled"] as? Bool, true)
        XCTAssertEqual(json["allowed_library_ids"] as? [String], ["2", "7"])
    }

    func testPrimaryProfileAndOlderServersOmitUnsupportedLimits() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api, target: "p-owner", modern: false)
        var draft = ProfileDraft(profile: edit.profile)
        draft.access.libraryRestrictionsEnabled = true
        draft.access.maxAdvisoryAge = 15
        draft.access.requireAdvisoryAge = true
        draft.access.requestsAllowed = false
        XCTAssertNil(draft.patch(for: edit))
        draft.chooseAvatar(.init(id: "farm-cow", label: "Cow", url: "/profile-avatars/farm-cow.png"))
        draft.pin = "4321"
        let patch = try XCTUnwrap(draft.patch(for: edit))
        XCTAssertEqual(patch.avatar, .set("preset:farm-cow"))
        XCTAssertEqual(patch.pin, .set("4321"))
        do {
            try await api.apiV2Client.deleteHouseholdProfile(edit)
            XCTFail("The primary profile must not be deletable")
        } catch APIv2Error.invalidCatalogQuery {}
        XCTAssertEqual(stub.methods, ["GET"])
    }

    func testAvatarUploadAndDeleteUseSeparateOperationsAndRejectAChangedManager() async throws {
        let (api, tokens) = try await client(profileId: "p-owner")
        let edit = try await household(api)
        stub.reply(200, try profileJSON(id: "p-other"))
        _ = try await api.apiV2Client.uploadHouseholdAvatar(edit, jpeg: Data([0xff, 0xd8, 0xff, 0xd9]))
        let upload = try XCTUnwrap(stub.requests.last)
        XCTAssertEqual(upload.path, "/api/v2/profiles/p-other/avatar")
        XCTAssertTrue(upload.header("Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        XCTAssertTrue(String(decoding: try XCTUnwrap(upload.body), as: UTF8.self).contains("name=\"avatar\""))
        stub.reply(204, "")
        try await api.apiV2Client.deleteHouseholdProfile(edit)
        XCTAssertEqual(stub.requests.last?.path, "/api/v2/profiles/p-other")
        await tokens.setProfileId("replacement")
        do {
            try await api.apiV2Client.deleteHouseholdProfile(edit)
            XCTFail("A stale editor cannot delete under the new profile")
        } catch is APIv2OwnerChangedBeforeDispatch {}
        XCTAssertEqual(stub.methods, ["GET", "PUT", "DELETE"])
    }

    func testWrongProfileInSuccessResponseLeavesSaveUnconfirmed() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api)
        var draft = ProfileDraft(profile: edit.profile)
        draft.name = "Sam"
        let patch = try XCTUnwrap(draft.patch(for: edit))
        for method in ["PATCH", "PUT"] {
            stub.reply(200, try profileJSON(id: "p-owner"))
            do {
                if method == "PATCH" {
                    _ = try await api.apiV2Client.saveHouseholdProfile(edit, patch: patch)
                } else {
                    _ = try await api.apiV2Client.uploadHouseholdAvatar(edit, jpeg: Data([0xff, 0xd8, 0xff, 0xd9]))
                }
                XCTFail("Accepted a response for another profile")
            } catch {
                XCTAssertEqual(MutationDelivery(error), .unconfirmed, method)
            }
        }
        XCTAssertEqual(stub.methods, ["GET", "PATCH", "PUT"])
    }

    func testMaturityExceptionsKeepCursorAndSeparateCollectionScopes() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api)
        XCTAssertTrue(edit.hasMaturityLimit)
        stub.reply(200, #"{"items":[],"page":{"has_more":true,"next_cursor":"second"}}"#)
        let first = try await api.apiV2Client.allowedTitles(edit, cursor: nil)
        XCTAssertTrue(first.items.isEmpty)
        stub.reply(200, #"{"items":[{"content_id":"movie:5","type":"movie","title":"Example"}],"page":{"has_more":false}}"#)
        let last = try await api.apiV2Client.allowedTitles(edit, cursor: first.page?.nextCursor)
        XCTAssertEqual(last.items.first?.contentId, "movie:5")
        XCTAssertTrue(stub.requests.last?.url?.query?.contains("cursor=second") == true)
        stub.reply(204, "")
        try await api.apiV2Client.setAllowance(edit, kind: .title, id: "movie-6", allow: true)
        try await api.apiV2Client.setAllowance(edit, kind: .personal, id: "abc", allow: false)
        try await api.apiV2Client.setAllowance(edit, kind: .server, id: "42", allow: false)
        XCTAssertEqual(stub.methods.suffix(3), ["PUT", "DELETE", "DELETE"])
        XCTAssertEqual(stub.requestedPaths.suffix(3), [
            "/api/v2/profiles/p-other/allowed-titles/movie-6",
            "/api/v2/profiles/p-other/allowed-collections/abc",
            "/api/v2/profiles/p-other/allowed-server-collections/42"
        ])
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
        XCTAssertEqual(profiles.first?.avatarEmoji, "preset:fox")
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
                {"id":"farm-red-tractor","label":"Trator vermelho","url":"/profile-avatars/farm-red-tractor.png",
                 "image_url":"/api/v2/profile-avatars/farm-red-tractor.0a.png?exp=1&sig=a"}]},
              {"id":"animals","label":"Animais","presets":[
                {"id":"farm-cow","label":"Vaca","url":"/profile-avatars/farm-cow.png",
                 "image_url":"https://other.example/api/v2/profile-avatars/farm-cow.0a.png"}]}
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
        XCTAssertEqual(categories.flatMap(\.presets).map(\.pictureURL), [
            "/api/v2/profile-avatars/farm-red-tractor.0a.png?exp=1&sig=a",
            "/profile-avatars/farm-cow.png",
        ])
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
        try await auth.renewOpenProfileProof(profileId: "p-owner", proof: .pin("1234"), verify: verify)
        var proof = await tokens.getProfileToken()
        var profileID = await tokens.getProfileId()
        XCTAssertEqual(proof, "pvt_fresh")
        XCTAssertEqual(profileID, "p-owner")

        // A token from a phone is the proof already: nothing is sent.
        let checked = stub.requests.count
        try await auth.renewOpenProfileProof(profileId: "p-owner", proof: .token("pvt_phone"), verify: verify)
        proof = await tokens.getProfileToken()
        XCTAssertEqual(proof, "pvt_phone")
        XCTAssertEqual(stub.requests.count, checked)
        stub.reply(200, #"{"valid":true,"profile_token":"pvt_fresh","expires_at":null}"#)
        try await auth.renewOpenProfileProof(profileId: "p-owner", proof: .pin("1234"), verify: verify)

        // A wrong PIN leaves the stored proof alone.
        stub.reply(200, #"{"valid":false,"expires_at":null}"#)
        do {
            try await auth.renewOpenProfileProof(profileId: "p-owner", proof: .pin("0000"), verify: verify)
            XCTFail("A PIN the server rejected must throw")
        } catch ProfileTransitionError.incorrectPIN {}
        proof = await tokens.getProfileToken()
        XCTAssertEqual(proof, "pvt_fresh")

        // Another profile's PIN is never checked here: the open profile
        // cannot change, and no request is sent.
        let sent = stub.requests.count
        do {
            try await auth.renewOpenProfileProof(profileId: "p-other", proof: .pin("1234"), verify: verify)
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
                try await AuthService(tokenStore: tokens).renewOpenProfileProof(profileId: "p-owner", proof: .pin("1234")) { _, _ in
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

    @MainActor
    func testStaleTileCannotStartSelectionAfterDeletionOrPINChange() {
        let tile = UserProfile(id: "p", name: "Sam", avatarEmoji: nil, hasPin: false, isChild: false)
        let locked = UserProfile(id: "p", name: "Sam", avatarEmoji: nil, hasPin: true, isChild: false)
        let picker = ProfileSelectionViewModel()
        picker.profiles = []
        XCTAssertFalse(picker.beginSelection(tile))
        picker.profiles = [locked]
        XCTAssertFalse(picker.beginSelection(tile))
        picker.profiles = [tile]
        XCTAssertTrue(picker.beginSelection(tile))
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
        XCTAssertNil(failure.resultOnDismiss)
    }

    func testCreateThatNeverConnectedIsADefiniteFailure() async throws {
        let api = try await api(profileId: "p-owner")
        stub.fail(.cannotConnectToHost)
        let failure = await createFailure(api)
        XCTAssertEqual(failure.title, "Couldn't Create Profile")
        XCTAssertNil(failure.resultOnDismiss)
    }

    /// Sent without an answer: the profile may exist, so the form is closed
    /// to show the refreshed list and the request is not sent again.
    func testUnansweredCreateIsNotResentAndClosesTheForm() async throws {
        let api = try await api(profileId: "p-owner")
        stub.fail(.networkConnectionLost)
        let failure = await createFailure(api)
        XCTAssertEqual(failure.title, "Profile May Have Been Created")
        XCTAssertEqual(failure.resultOnDismiss, .reload)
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
        XCTAssertEqual(failure.resultOnDismiss, .reload)
        XCTAssertEqual(stub.requests.count, 1)
    }

    /// A 2xx other than the declared 201 means the server acted: the profile
    /// may exist, so the form closes instead of inviting a duplicate.
    func testCreateAnsweredWithAnUnexpectedSuccessStatusClosesTheForm() {
        let failure = CreateProfileFailure(APIv2Error.httpStatus(200))
        XCTAssertEqual(failure.title, "Profile May Have Been Created")
        XCTAssertEqual(failure.resultOnDismiss, .reload)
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

#if os(iOS) || os(tvOS)
extension ProfilesV2Tests {
    @MainActor
    func testProfileEditorRendersTheSavedNameAndKeepsThePINPrivate() async throws {
        let api = try await api(profileId: "p-owner")
        let edit = try await household(api)
        let host = UIHostingController(rootView: ProfileEditorView(edit: edit) { _ in })
        #if os(tvOS)
        let sizes = [CGSize(width: 1920, height: 1080)]
        #else
        // Include the short sheet on both Duo displays, with room reserved
        // for the system toolbar on the cover display.
        let sizes = [
            CGSize(width: 375, height: 780), CGSize(width: 382, height: 662),
            CGSize(width: 652, height: 661), CGSize(width: 690, height: 940)
        ]
        #endif
        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: sizes[0]))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func fields(in view: UIView) -> [UITextField] {
            if let field = view as? UITextField { return [field] }
            return view.subviews.flatMap { fields(in: $0) }
        }
        for size in sizes {
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(2)
            while fields(in: host.view).count < 2 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            host.view.layoutIfNeeded()
            let inputs = fields(in: host.view)
            XCTAssertTrue(inputs.contains { !$0.isSecureTextEntry && $0.text == edit.profile.name })
            XCTAssertTrue(inputs.contains { $0.isSecureTextEntry && ($0.text ?? "").isEmpty })
            for field in inputs {
                let rect = field.convert(field.bounds, to: host.view)
                XCTAssertGreaterThan(rect.width, 0)
                XCTAssertGreaterThanOrEqual(rect.minX, -1)
                XCTAssertLessThanOrEqual(rect.maxX, host.view.bounds.width + 1)
                #if os(iOS)
                // A Form can mount rows beyond its visible bounds.
                var visible = host.view.safeAreaLayoutGuide.layoutFrame
                var ancestor = field.superview
                while let view = ancestor, view !== host.view {
                    if let scroll = view as? UIScrollView {
                        let viewport = scroll.bounds.inset(by: scroll.adjustedContentInset)
                        visible = visible.intersection(scroll.convert(viewport, to: host.view))
                    } else if view.clipsToBounds {
                        visible = visible.intersection(view.convert(view.bounds, to: host.view))
                    }
                    ancestor = view.superview
                }
                XCTAssertTrue(visible.insetBy(dx: -1, dy: -1).contains(rect), "\(rect) outside \(visible) at \(size)")
                #endif
            }
        }
    }
}
#endif
