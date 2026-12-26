import XCTest
@testable import Silo

@MainActor
final class MediaIssueTests: XCTestCase {
    private let stub = APIv2TestStub()
    private let available = #"{"state":"available","allowed":true,"categories":["audio","unknown","video","other"],"shared_with_tracker":true,"tracker_categories":["audio"]}"#
    private let report = #"{"id":"report-1","issue_id":"group-9","category":"audio","status":"open","receipt":false,"target":{"kind":"movie","title":"Sample","content_id":"9007199254740993"},"version":null,"description":"Sound","created_at":"2026-12-01T12:34:56.000Z","updated_at":"2026-12-01T12:34:56.000Z"}"#

    private func client() async throws -> (APIv2Client, CapturedOrdinaryRequestAuth) {
        let name = "MediaIssueTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test")
        await tokens.setServerUrl("https://reports.example")
        await tokens.saveTokens(accessToken: "test-access", refreshToken: "test-refresh")
        await tokens.setProfileId("profile")
        let auth = await tokens.captureOrdinaryRequestAuth()
        return (APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens),
                            tokenStore: tokens, isUpdateRequired: { false }), try XCTUnwrap(auth))
    }

    private var submission: IssueSubmission {
        IssueDraft.submission(.init(target: .init(kind: .season, contentId: "90210-S03"), title: "Sample"),
                              category: .audio, note: "", fileId: nil, previous: nil)
    }

    func testDraftRequiresFreshAudienceAndCannotFollowAnAccountSwitch() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        XCTAssertEqual(session.status.choices, [.audio, .other, .video])
        XCTAssertNil(session.status.shares(nil))
        XCTAssertEqual(session.status.shares(.audio), true)
        XCTAssertEqual(session.status.shares(.video), false)
        let draft = IssueDraft(.init(target: .init(kind: .season, contentId: "90210-S03"), title: "Sample"), session: session)
        draft.category = .audio
        XCTAssertFalse(draft.canSend)
        stub.hold()
        let shell = Task { await store.refresh() }
        await stub.waitUntilHeld()
        stub.reply(200, available.replacingOccurrences(of: "[\"audio\"]", with: "[]"))
        await draft.refresh()
        stub.release()
        _ = await shell.value
        XCTAssertTrue(draft.canSend)
        XCTAssertEqual(session.status.shares(.video), true)
        store.requireFreshCheck()
        XCTAssertFalse(draft.canSend)
        stub.fail(.notConnectedToInternet)
        await store.refresh()
        XCTAssertFalse(draft.canSend)
        stub.reply(200, available)
        await draft.refresh()
        XCTAssertTrue(draft.canSend)
        let count = stub.requests.count
        await api.tokenStore.setProfileId("someone-else")
        await draft.send()
        XCTAssertEqual(stub.requests.count, count)
        do {
            _ = try await api.createIssue(submission, auth: auth)
            XCTFail("Dispatched with the wrong profile")
        } catch { XCTAssertEqual(stub.requests.count, count) }
    }

    func testCommentSharingDoesNotChangeInitialReportAudience() throws {
        let body = #"{"state":"available","allowed":true,"shared_with_tracker":false,"comments_shared_with_tracker":true}"#
        let status = try HTTPClient.makeJSONDecoder().decode(IssueStatus.self, from: Data(body.utf8))
        XCTAssertEqual(status.commentsSharedWithTracker, true)
        XCTAssertEqual(status.shares(nil), false)
        XCTAssertEqual(status.shares(.audio), false)
    }

    func testRealtimeCommandsSupersedeTheIssuePauseEvenWhenAlreadyPaused() async throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.handleNowPlayingPause()
        let firstPause = player.viewerTransportCommandCount
        player.resumeAfterIssuePause(ifUnchangedSince: firstPause)
        XCTAssertTrue(player.aetherPlaybackController.shouldPlayWhenReady)

        for name in [PlaybackRealtimeCommandName.pause, .stop, .terminate] {
            player.handleNowPlayingPause()
            let stamp = player.viewerTransportCommandCount
            let body = #"{"type":"command","command_id":"c","session_id":"s","name":"\#(name.rawValue)","issued_by":{"kind":"admin"}}"#
            let command = try JSONDecoder().decode(PlaybackRealtimeCommandEnvelope.self, from: Data(body.utf8))
            try await player.handleRealtimeCommand(command)
            XCTAssertEqual(player.viewerTransportCommandCount, stamp + 1)
            player.resumeAfterIssuePause(ifUnchangedSince: stamp)
            XCTAssertFalse(player.aetherPlaybackController.shouldPlayWhenReady)
            XCTAssertFalse(player.playIntent(since: stamp, fallback: true))
        }
    }

    func testStaleProbeFailureCannotDenyTheReplacementCredential() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        stub.reply(403, "{}")
        stub.hold()
        let probe = Task { await store.refresh() }
        await stub.waitUntilHeld()
        await api.tokenStore.saveTokens(accessToken: "new-access", refreshToken: "new-refresh")
        stub.release()
        _ = await probe.value
        XCTAssertFalse(api.tokenStore.ownerSnapshot.matches(auth))
        XCTAssertFalse(store.resolved)
        XCTAssertTrue(store.session === session)
        XCTAssertEqual(session.access, .checking)
        XCTAssertNil(store.available)
    }

    func testOnlyDefinitiveDenialRevokesTheGrant() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(503, "{}")
        await store.refresh()
        XCTAssertFalse(store.resolved)
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        stub.sequence([.json(403, "{}"), .json(200, available)])
        do {
            _ = try await session.perform { try await $0.createIssue(submission, auth: $1) }
            XCTFail("Accepted a refused write")
        } catch { XCTAssertEqual(error as? IssueFailure, .forbidden) }
        XCTAssertTrue(session.ready)
        stub.reply(409, #"{"type":"capability_disabled","status":409,"title":"Disabled","detail":"Off"}"#)
        do {
            _ = try await session.perform { try await $0.createIssue(submission, auth: $1) }
            XCTFail("Accepted a disabled capability")
        } catch { XCTAssertEqual(error as? IssueFailure, .disabled) }
        XCTAssertTrue(store.resolved)
        XCTAssertNil(store.session)
    }

    func testSameOwnerRefreshKeepsSuccessfulCreateAndBlocksDoubleSubmission() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let draft = IssueDraft(.init(target: submission.target, title: "Sample"), session: try XCTUnwrap(store.available))
        await draft.refresh()
        draft.category = .audio
        stub.reply(path: "/api/v2/issues", 201, report)
        stub.hold(path: "/api/v2/issues")
        let first = Task { await draft.send() }
        await stub.waitUntilHeld()
        await store.refresh()
        await draft.send()
        stub.release()
        await first.value
        XCTAssertEqual(draft.sent, "report-1")
        XCTAssertNil(draft.failure)
        XCTAssertEqual(stub.methods.filter { $0 == "POST" }.count, 1)
    }

    func testFrozenPlaybackAndSubmissionIDsMatchTheWireBody() async throws {
        let (api, auth) = try await client()
        let snapshot = try XCTUnwrap(IssueSubject.Playback(sessionId: "owned", fileId: 43, seconds: 754.322, subtitleDelayMs: -250))
        let subject = IssueSubject(target: .init(kind: .episode, contentId: "9007199254740993"), title: "Sample", playback: snapshot)
        let original = IssueDraft.submission(subject, category: .audio, note: " Sound ", fileId: nil, previous: nil)
        let retry = IssueDraft.submission(subject, category: .audio, note: "Sound\n", fileId: nil, previous: original)
        let changed = IssueDraft.submission(subject, category: .audio, note: "More", fileId: nil, previous: retry)
        XCTAssertEqual(original, retry)
        XCTAssertNotEqual(changed.submissionId, retry.submissionId)
        stub.reply(201, report)
        let sent = try await api.createIssue(retry, auth: auth)
        XCTAssertEqual(sent.id, "report-1")
        let request = try XCTUnwrap(stub.requests.first)
        XCTAssertEqual(request.header("X-Profile-Id"), "profile")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body["target"] as? [String: String], ["kind": "episode", "content_id": "9007199254740993"])
        XCTAssertEqual(body["playback_session_id"] as? String, "owned")
        XCTAssertEqual(body["media_file_id"] as? String, "43")
        XCTAssertEqual(body["position_ms"] as? Int, 754322)
        XCTAssertEqual(body["client_observations"] as? [String: Int], ["subtitle_delay_ms": -250])
        XCTAssertEqual(body["description"] as? String, "Sound")
        XCTAssertNil(IssueSubject.Playback(sessionId: "owned", fileId: 43, seconds: .infinity, subtitleDelayMs: 1))
        let bounded = IssueSubject.Playback(sessionId: "owned", fileId: 43, seconds: -1, subtitleDelayMs: 600001,
                                            droppedFrames: 100_000_001, decoder: String(repeating: "😀", count: 17))
        XCTAssertEqual(bounded?.positionMs, 0)
        XCTAssertNil(bounded?.observations)
    }

    #if !os(tvOS)
    func testPendingLinkRetriesColdFailureOnceAndStopsAtDefinitiveDenial() async throws {
        let (api, auth) = try await client()
        let owner = APIv2Client.requestIdentity(auth, profile: "profile")
        let store = IssueStore(client: api) { owner }
        stub.reply(503, "{}")
        await store.refresh()
        XCTAssertNil(store.session)
        XCTAssertFalse(store.resolved)
        let attempts = stub.requests.count
        stub.reply(200, available)
        await store.resolvePendingLink(for: owner, retryDelay: .zero)
        XCTAssertEqual(stub.requests.count, attempts + 1)
        XCTAssertNotNil(store.available)

        store.reset()
        stub.reply(403, "{}")
        await store.resolvePendingLink(for: owner, retryDelay: .zero)
        XCTAssertEqual(stub.requests.count, attempts + 2)
        XCTAssertTrue(store.resolved)
        XCTAssertNil(store.available)
        await store.refreshIfUnresolved()
        XCTAssertEqual(stub.requests.count, attempts + 2)
    }

    func testFailedLinkRetryLeavesAccessOpenToTheNextConfigurationRefresh() async throws {
        let (api, auth) = try await client()
        let owner = APIv2Client.requestIdentity(auth, profile: "profile")
        let store = IssueStore(client: api) { owner }
        stub.reply(200, "{}")
        await store.resolvePendingLink(for: owner, retryDelay: .zero)
        XCTAssertFalse(store.resolved)
        XCTAssertEqual(stub.requests.count, 2)
        stub.reply(200, available)
        await store.refreshIfUnresolved()
        XCTAssertNotNil(store.available)
        XCTAssertEqual(stub.requests.count, 3)
    }

    func testSameOwnerRefreshKeepsCommentAndWithdrawalAcknowledgements() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        for action in [IssueAction.comment("Once", disclosed: false), .withdraw] {
            let path = "/api/v2/issues/report-1" + (action == .withdraw ? "" : "/comments")
            stub.reply(path: path, action == .withdraw ? 204 : 201, "{}")
            stub.hold(path: path)
            let write = Task {
                try await session.perform { try await $0.updateIssue("report-1", action: action, auth: $1) }
            }
            await stub.waitUntilHeld()
            await store.refresh()
            stub.release()
            switch (action, try await write.value) {
            case (.comment, .commented), (.withdraw, .withdrawn): break
            default: XCTFail("Wrong acknowledgement")
            }
            XCTAssertEqual(stub.requestedPaths.filter { $0 == path }.count, 1)
        }
    }

    func testAcknowledgementCannotCrossAnOwnerReset() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        stub.reply(204, "")
        stub.hold()
        let write = Task {
            try await session.perform { try await $0.updateIssue("report-1", action: .withdraw, auth: $1) }
        }
        await stub.waitUntilHeld()
        store.reset()
        stub.release()
        do {
            _ = try await write.value
            XCTFail("Accepted an acknowledgement from a previous session")
        } catch is CancellationError {}
    }

    func testDelayedMutationCannotRestoreDetailsAfterAccessRefresh() async throws {
        let (api, auth) = try await client()
        let store = IssueStore(client: api) { APIv2Client.requestIdentity(auth, profile: "profile") }
        stub.reply(200, available)
        await store.refresh()
        let session = try XCTUnwrap(store.available)
        stub.reply(path: "/api/v2/issues/report-1/resolve", 200, report)
        stub.hold(path: "/api/v2/issues/report-1/resolve")
        let action = Task {
            try await session.perform { try await $0.updateIssue("report-1", action: .resolve, auth: $1) }
        }
        await stub.waitUntilHeld()
        await store.refresh()
        stub.release()
        do {
            _ = try await action.value
            XCTFail("Restored a report read before the access change")
        } catch is CancellationError {}
        XCTAssertTrue(session.ready)
        XCTAssertEqual(stub.methods.filter { $0 == "POST" }.count, 1)
    }

    func testReceiptReplacesFullReportAndRepeatedCursorStopsPaging() async throws {
        let (api, auth) = try await client()
        var page = IssuePage()
        let receipt = report.replacingOccurrences(of: "false", with: "true")
            .replacingOccurrences(of: "9007199254740993", with: "")
        for value in [report, receipt] {
            stub.reply(200, #"{"items":[\#(value)],"page":{"has_more":true,"next_cursor":"opaque+"}}"#)
            let response = try await api.issues(status: "open", cursor: page.cursor, auth: auth)
            page.append(response)
        }
        XCTAssertEqual(stub.requests.last?.query["cursor"], "opaque+")
        XCTAssertEqual(stub.requests.last?.query["status"], "open")
        XCTAssertNil(page.cursor)
        XCTAssertEqual(page.reports.count, 1)
        XCTAssertNil(page.reports.first?.details)
    }
    #endif

    func testQuotaSignals() async throws {
        let (api, auth) = try await client()
        for (headers, expected) in [([String:String](), IssueFailure.quota), (["Retry-After":"15"], .later)] {
            stub.reply(429, "{}", headers: headers)
            do {
                _ = try await api.createIssue(submission, auth: auth)
                XCTFail("Accepted a rate limit")
            } catch { XCTAssertEqual(error as? IssueFailure, expected) }
        }
    }

    #if !os(tvOS)
    func testNonReplayableComments() async throws {
        let (api, auth) = try await client()
        for shared in [false, true] {
            stub.reply(201, "{}")
            _ = try await api.updateIssue("report-1", action: .comment("Test", disclosed: shared), auth: auth)
            let data = try XCTUnwrap(stub.requests.last?.body)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["tracker_disclosure_shown"] as? Bool, shared ? true : nil)
        }
        let count = stub.requests.count
        stub.fail()
        do {
            _ = try await api.updateIssue("report-1", action: .comment("Once", disclosed: false), auth: auth)
            XCTFail("Accepted a lost response")
        } catch { XCTAssertEqual(stub.requests.count, count + 1) }
        XCTAssertEqual(stub.requestedPaths.last, "/api/v2/issues/report-1/comments")
        XCTAssertEqual(APIv2MutationCatalog.operation(method: "POST", path: "/api/v2/issues/report-1/comments")?.replaysAfterRefresh, false)
    }
    #endif

    func testUnicodeAndVersionSelectionDoNotExposePaths() throws {
        let full = String(repeating: "e\u{0301}", count: 1000)
        XCTAssertTrue(IssueText.valid(full))
        XCTAssertFalse(IssueText.valid(full + "😀"))
        XCTAssertFalse(IssueText.valid("bad\0text"))
        let files = try HTTPClient.makeJSONDecoder().decode([FileVersion].self, from: Data(
            #"[{"file_id":1,"file_name":"/private/name","resolution":"HD"},{"file_id":2,"resolution":"HD"},{"file_id":3,"presentation_part_index":2,"presentation_part_total":2}]"#.utf8))
        let subject = IssueSubject.video(kind: .movie, id: "film", title: "Film", files: files, variants: nil, selected: 2)
        XCTAssertEqual(Set(subject.versions.map(\.label)).count, 3)
        XCTAssertFalse(subject.versions.contains { $0.label.contains("private") })
        XCTAssertEqual(subject.selectedFileId, "2")
        XCTAssertNil(IssueSubject.video(kind: .movie, id: "film", title: "Film", files: [files[0]], variants: nil, selected: 1).selectedFileId)
    }

    #if !os(tvOS)
    func testIssueLinksAcceptOneSafeReportSegmentOrTheList() {
        XCTAssertNotNil(IssueLink(path: ""))
        XCTAssertEqual(IssueLink(path: "/report-1")?.id, "report-1")
        for invalid in ["/..", "/.", "//foo", "/a/b", "/a%2fb", "/a?b", "/status"] {
            XCTAssertNil(IssueLink(path: invalid))
        }
        #if os(iOS)
        XCTAssertEqual(ApplePushDeepLinkCoordinator.deepLinkURL(fromDisplayURL: "/issues")?.host, "issues")
        XCTAssertEqual(ApplePushDeepLinkCoordinator.deepLinkURL(fromDisplayURL: "/issues/report-1")?.path, "/report-1")
        XCTAssertNil(ApplePushDeepLinkCoordinator.deepLinkURL(fromDisplayURL: "/issues/a/b"))
        XCTAssertNil(ApplePushDeepLinkCoordinator.deepLinkURL(fromDisplayURL: "/item"))
        XCTAssertTrue(Route.issues(nil).opensInsideItemDetail)
        #endif
    }
    #endif
}
