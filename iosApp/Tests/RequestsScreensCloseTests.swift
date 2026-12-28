import Foundation
import SwiftUI
import XCTest
@testable import Silo

/// Open Requests screens close once the server answers that requests are
/// unavailable (1.0 Requests AC7), back to whatever opened them, and never
/// while the answer is unknown or after a failed probe.
@MainActor
final class RequestsScreensCloseTests: XCTestCase {
    private struct ProbeFailed: Error {}

    func testOnlyActiveUnlockedWindowResumesConfiguration() {
        XCTAssertEqual(ConfigurationVisibility.visibility(authenticated: true, scenePhase: .background), false)
        XCTAssertNil(ConfigurationVisibility.visibility(authenticated: true, scenePhase: .inactive))
        XCTAssertEqual(ConfigurationVisibility.visibility(authenticated: false, scenePhase: .active), false)
        XCTAssertEqual(ConfigurationVisibility.visibility(authenticated: true, scenePhase: .active), true)
    }

    func testRemovalPurgesLatePreferenceWritesOnlyOnCommit() {
        let account = UUID().uuidString
        let owner = HTTPRequestIdentity(serverId: "test", serverURL: "https://test.invalid",
                                        profileId: "p", clientFamily: "ios", localAccountId: account)
        let key = owner.accountScopedKey("silo.test")
        let defaults = SharedDefaults.shared
        defer { defaults.removeObject(forKey: key) }
        let first = AccountLocalData.beginRemoval(serverId: "test", localAccountId: account)
        let second = AccountLocalData.beginRemoval(serverId: "test", localAccountId: account)
        defaults.set(Data([1]), forKey: key)
        AccountLocalData.endRemoval(first)
        XCTAssertNotNil(defaults.data(forKey: key))
        XCTAssertFalse(AccountLocalData.permitsWrite(owner))
        AccountLocalData.endRemoval(second, committed: true)
        XCTAssertNil(defaults.data(forKey: key))
        XCTAssertTrue(AccountLocalData.permitsWrite(owner))
    }

    private static func status(available: Bool) -> RequestsFeatureStatus {
        RequestsFeatureStatus(requestsEnabled: available, state: available ? "available" : "disabled", allowed: true)
    }

    func testReturningSlotDoesNotGrantAccessAndLateAnswerCannotMoveTheNextProfile() async throws {
        var resume: CheckedContinuation<RequestsFeatureStatus, Never>?
        var calls = 0
        let store = RequestsFeatureStore {
            calls += 1
            return await withCheckedContinuation { resume = $0 }
        }
        let first = HTTPRequestIdentity(serverId: "server", serverURL: "https://test.invalid",
                                        profileId: "one", clientFamily: "ios", localAccountId: "a")
        let second = HTTPRequestIdentity(serverId: "server", serverURL: "https://test.invalid",
                                         profileId: "one", clientFamily: "ios", localAccountId: "b")
        XCTAssertNotEqual(SessionConfiguration.key(for: first), SessionConfiguration.key(for: second))
        store.select(first, hint: true)
        XCTAssertTrue(store.showsEntry)
        XCTAssertFalse(store.isEnabled)
        let initial = Task { await store.ensureAccess() }
        guard await eventually({ resume != nil }) else { return XCTFail("the access check never started") }
        let duplicate = Task { await store.ensureAccess() }
        await Task.yield()
        XCTAssertEqual(calls, 1)
        store.select(second, hint: true)
        resume?.resume(returning: Self.status(available: false))
        await initial.value
        await duplicate.value
        XCTAssertTrue(store.showsEntry)
        XCTAssertFalse(store.isResolved)
    }

    func testSuspensionKeepsGeometryAndWithdrawsGrantUntilSelectionCommits() async {
        let store = RequestsFeatureStore { Self.status(available: true) }
        let account = HTTPRequestIdentity(serverId: "s", serverURL: "https://test.invalid",
                                          profileId: "p", clientFamily: "ios", localAccountId: "a")
        store.select(account, hint: true)
        XCTAssertFalse(store.permits(account))
        await store.ensureAccess()
        XCTAssertTrue(store.permits(account))
        store.suspend()
        XCTAssertTrue(store.showsEntry)
        XCTAssertFalse(store.permits(account))
        store.select(nil)
        XCTAssertFalse(store.showsEntry)
        store.select(account, hint: true)
        XCTAssertTrue(store.showsEntry)
        XCTAssertFalse(store.permits(account))
    }

    func testRecheckPreservesMountedOwnerButBlocksReadsUntilConfirmed() async {
        var response: Result<RequestsFeatureStatus, Error> = .success(Self.status(available: true))
        let store = RequestsFeatureStore { try response.get() }
        let owner = HTTPRequestIdentity(serverId: "s", serverURL: "https://test.invalid",
                                        profileId: "p", clientFamily: "ios", localAccountId: "a")
        store.select(owner, hint: true)
        await store.ensureAccess()
        let mounted = store.generation
        XCTAssertTrue(store.permits(owner))
        store.requireFreshCheck()
        XCTAssertFalse(store.permits(owner))
        response = .failure(ProbeFailed())
        await store.ensureAccess()
        XCTAssertTrue(store.checkFailed)
        XCTAssertTrue(store.isEnabled)
        XCTAssertFalse(store.canSend)
        XCTAssertEqual(store.generation, mounted)
        response = .success(Self.status(available: true))
        await store.ensureAccess()
        XCTAssertEqual(store.generation, mounted)
        XCTAssertTrue(store.permits(owner))
        response = .success(Self.status(available: false))
        store.requireFreshCheck()
        await store.ensureAccess()
        XCTAssertFalse(store.showsEntry)
        XCTAssertFalse(store.permits(owner))
    }

    func testParkedReplyCannotRestoreSlotDuringAccountRemoval() async {
        let owner = HTTPRequestIdentity(serverId: "s", serverURL: "https://test.invalid",
                                        profileId: "p", clientFamily: "ios", localAccountId: "a")
        var resume: CheckedContinuation<Void, Never>?
        var calls = 0
        let store = RequestsFeatureStore {
            calls += 1
            if calls == 1 { await withCheckedContinuation { resume = $0 } }
            return Self.status(available: true)
        }
        store.select(owner, hint: false)
        let task = Task { await store.ensureAccess() }
        guard await eventually({ resume != nil }) else { return XCTFail("the access check never started") }
        let removal = AccountLocalData.beginRemoval(serverId: "s", localAccountId: "a")
        let other = HTTPRequestIdentity(serverId: "s", serverURL: "https://test.invalid",
                                        profileId: "p", clientFamily: "ios", localAccountId: "b")
        XCTAssertTrue(AccountLocalData.permitsWrite(other))
        resume?.resume()
        await task.value
        XCTAssertFalse(store.showsEntry)
        await store.recheckAfterRefusedRemoval(removal)
        XCTAssertEqual(calls, 1)
        AccountLocalData.endRemoval(removal)
        XCTAssertTrue(AccountLocalData.permitsWrite(owner))
        await store.recheckAfterRefusedRemoval(removal)
        XCTAssertEqual(calls, 2)
        XCTAssertTrue(store.permits(owner))
    }

    func testHintSurvivesFailureButOnlyConfirmedDenialRemovesIt() async {
        var next: Result<RequestsFeatureStatus, Error> = .failure(ProbeFailed())
        let store = RequestsFeatureStore { try next.get() }
        let identity = HTTPRequestIdentity(serverId: "s", serverURL: "https://test.invalid",
                                           profileId: "p", clientFamily: "ios", localAccountId: "a")
        store.select(identity, hint: true)
        await store.ensureAccess()
        XCTAssertTrue(store.showsEntry)
        XCTAssertEqual(store.access, .failed)
        next = .success(Self.status(available: true))
        await store.ensureAccess()
        XCTAssertTrue(store.isEnabled)
        next = .success(Self.status(available: false))
        await store.ensureAccess(force: true)
        XCTAssertTrue(store.isKnownUnavailable)
        XCTAssertFalse(store.showsEntry)
    }

    #if !os(tvOS)
    func testDeferredSyncIsClaimedOnceAcrossOverlappingWakesAndCancellation() throws {
        var cycle = DownloadManager.SyncCycle()
        XCTAssertNil(cycle.recover())
        let foreground = cycle.begin()
        let push = cycle.begin()
        XCTAssertFalse(cycle.checked(push, usable: false))
        XCTAssertNil(cycle.recover())
        XCTAssertTrue(cycle.checked(foreground, usable: true))
        cycle.finish(foreground, completed: false)
        let retry = try XCTUnwrap(cycle.recover())
        XCTAssertNil(cycle.recover())
        let overlapping = cycle.begin()
        cycle.finish(retry, completed: true)
        XCTAssertFalse(cycle.checked(overlapping, usable: true))
        XCTAssertNil(cycle.recover())
        let later = cycle.begin()
        XCTAssertTrue(cycle.checked(later, usable: true))
        cycle = DownloadManager.SyncCycle()
        cycle.finish(later, completed: false)
        XCTAssertNil(cycle.recover())
    }

    func testCapabilityAgeDoesNotTrustClockRollbackOrExtendLiveAnswers() {
        let now = Date()
        XCTAssertTrue(DownloadManager.capabilityDue(fetchedAt: nil, now: now))
        XCTAssertTrue(DownloadManager.capabilityDue(fetchedAt: now.addingTimeInterval(5), now: now))
        XCTAssertFalse(DownloadManager.capabilityDue(fetchedAt: now.addingTimeInterval(-299), now: now))
        XCTAssertTrue(DownloadManager.capabilityDue(fetchedAt: now, now: now, elapsed: .seconds(300)))
    }
    #endif

    // MARK: Which routes close

    func testOnlyTheRequestsPagesOnTopClose() {
        XCTAssertEqual(RequestsRouteVisibility.requestsRoutesOnTop(
            [.settings, .requestsHub, .myRequests, .requestDetail(mediaType: .movie, tmdbId: 949)]), 3)
        XCTAssertEqual(RequestsRouteVisibility.requestsRoutesOnTop(
            [.requestsHub, .requestDiscoverRow(key: "r_anime", title: "Anime")]), 2)
        // A title opened from Requests stays in view; the hub under it waits.
        XCTAssertEqual(RequestsRouteVisibility.requestsRoutesOnTop(
            [.requestsHub, .itemDetail(contentId: "movie-1")]), 0)
        XCTAssertEqual(RequestsRouteVisibility.requestsRoutesOnTop(
            [.requestsHub, .itemDetail(contentId: "movie-1"), .requestDetail(mediaType: .series, tmdbId: 1399)]), 1)
        XCTAssertEqual(RequestsRouteVisibility.requestsRoutesOnTop([]), 0)
    }

    // MARK: When they close

    func testOnlyAnAnsweredUnavailableProbeCountsAsOff() async {
        var next: Result<RequestsFeatureStatus, Error> = .failure(ProbeFailed())
        let store = RequestsFeatureStore(probe: { try next.get() })
        XCTAssertFalse(store.isKnownUnavailable, "unknown before the first answer")

        await store.refresh()
        XCTAssertFalse(store.isKnownUnavailable, "a failed first probe is still unknown")

        next = .success(Self.status(available: true))
        await store.refresh()
        XCTAssertFalse(store.isKnownUnavailable)

        next = .failure(ProbeFailed())
        await store.refresh()
        XCTAssertTrue(store.isEnabled, "a transient failure keeps the open screens")
        XCTAssertFalse(store.isKnownUnavailable)

        next = .success(Self.status(available: false))
        await store.refresh()
        XCTAssertTrue(store.isKnownUnavailable)

        store.reset()
        XCTAssertFalse(store.isKnownUnavailable, "a reset (profile or server switch) is unknown again")
    }

    func testAProbeFromBeforeAResetIsDiscarded() async {
        var store: RequestsFeatureStore!
        store = RequestsFeatureStore(probe: {
            // The profile switches while this probe is in flight.
            store.reset()
            return Self.status(available: false)
        })
        await store.refresh()
        XCTAssertFalse(store.isKnownUnavailable)
    }

    func testAnOlderProbeCannotOverwriteANewerAnswer() async {
        var parked: CheckedContinuation<Void, Never>?
        var calls = 0
        let store = RequestsFeatureStore(probe: {
            calls += 1
            guard calls == 1 else { return Self.status(available: false) }
            // The first probe answers "available" only after a newer one.
            await withCheckedContinuation { parked = $0 }
            return Self.status(available: true)
        })
        let older = Task { await store.refresh() }
        guard await eventually({ parked != nil }) else { return XCTFail("the older probe never started") }

        await store.refresh()
        XCTAssertTrue(store.isKnownUnavailable)
        parked?.resume()
        await older.value
        XCTAssertTrue(store.isKnownUnavailable, "the newer disabled answer stands")
    }

    func testANewerProbeThatFailsKeepsAnOlderAnswer() async {
        var parked: CheckedContinuation<Void, Never>?
        var calls = 0
        let store = RequestsFeatureStore(probe: {
            calls += 1
            guard calls == 1 else { throw ProbeFailed() }
            // The first probe answers "disabled" only after a newer one failed.
            await withCheckedContinuation { parked = $0 }
            return Self.status(available: false)
        })
        let older = Task { await store.refresh() }
        guard await eventually({ parked != nil }) else { return XCTFail("the older probe never started") }

        await store.refresh()
        XCTAssertFalse(store.isResolved)
        parked?.resume()
        await older.value
        XCTAssertTrue(store.isKnownUnavailable, "the older answer is the newest one there is")
    }

    func testOnlyCapabilityOffAndRefusedProblemsTriggerAReprobe() throws {
        func problem(_ id: String) throws -> Error {
            let body = #"{"type":"https://siloserver.org/docs/api/v2/problems/\#(id)","title":"T","status":409,"detail":"d"}"#
            return APIv2Error.problem(try HTTPClient.makeJSONDecoder().decode(APIv2Problem.self, from: Data(body.utf8)))
        }
        for id in ["capability_disabled", "capability_not_configured", "capability_unsupported", "permission_denied"] {
            XCTAssertTrue(RequestsFeatureStore.shouldReprobe(after: try problem(id)), id)
        }
        XCTAssertFalse(RequestsFeatureStore.shouldReprobe(after: try problem("conflict")))
        XCTAssertFalse(RequestsFeatureStore.shouldReprobe(after: ProbeFailed()))
    }

    // MARK: Router

    func testClosingPopsTheRequestsPagesBackToWhatOpenedThem() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .settings)
        router.navigate(to: .requestsHub)
        router.navigate(to: .myRequests)
        router.closeRequestsScreens()
        XCTAssertEqual(router.visiblePushedRoutes, [.settings])
        XCTAssertEqual(router.path.count, 1)
    }

    func testClosingLeavesOtherPagesAlone() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .requestsHub)
        router.navigate(to: .settings)
        router.closeRequestsScreens()
        XCTAssertEqual(router.path.count, 2)

        // Back onto the hub: it closes on the next check.
        router.goBack()
        router.closeRequestsScreens()
        XCTAssertTrue(router.path.isEmpty)
    }

    #if os(iOS)
    func testUnavailableRequestsCloseOnInactiveTabsWithoutPoppingOtherPages() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .settings)
        router.navigate(to: .requestsHub)
        router.activeDestinationID = .app(.search)
        router.navigate(to: .myRequests)
        router.navigate(to: .settings)

        router.closeRequestsScreens()

        XCTAssertEqual(router.visiblePushedRoutes(for: .app(.home)), [.settings])
        XCTAssertEqual(router.visiblePushedRoutes, [.myRequests, .settings])
    }

    func testARequestDetailCardCloses() {
        let router = AppRouter()
        router.authState = .authenticated
        router.navigate(to: .requestsHub)
        router.navigate(to: .requestDetail(mediaType: .movie, tmdbId: 949))
        XCTAssertNotNil(router.presentedItemDetail?.request)

        router.closeRequestsScreens()
        XCTAssertNil(router.presentedItemDetail)
        XCTAssertEqual(router.path.count, 1, "the hub behind the card waits until it is in view")

        router.closeRequestsScreens()
        XCTAssertTrue(router.path.isEmpty)
    }

    func testARequestPagePushedInsideATitleCardPopsOnlyThatPage() {
        let router = AppRouter()
        router.authState = .authenticated
        router.presentItemDetail(contentId: "movie-1")
        router.navigate(to: .requestDetail(mediaType: .movie, tmdbId: 949))
        XCTAssertEqual(router.itemDetailPath.count, 1)

        router.closeRequestsScreens()
        XCTAssertEqual(router.presentedItemDetail?.contentId, "movie-1")
        XCTAssertTrue(router.itemDetailPath.isEmpty)
    }
    #endif
}

@MainActor
final class SessionConfigurationTests: XCTestCase {
    func testRenewalReservesTimeForATicketAndBoundsOverlapForShortConnections() {
        func lead(lifetime: Int, latency: Int) -> Duration {
            HomeWatchStateRealtime.Ticket(ticket: "test", expiresIn: 15, maxConnectionSeconds: lifetime,
                                          protocol: "silo.events.v2").renewalLead(ticketLatency: .seconds(latency))
        }
        XCTAssertEqual(lead(lifetime: 300, latency: 1), .seconds(20))
        XCTAssertEqual(lead(lifetime: 300, latency: 8), .seconds(24))
        XCTAssertEqual(lead(lifetime: 300, latency: 15), .seconds(30))
        XCTAssertEqual(lead(lifetime: 20, latency: 10), .seconds(5))
        XCTAssertEqual(lead(lifetime: 1, latency: 1), .milliseconds(250))
    }

    func testSettingsFramesDistinguishAccountDefaultsProfileAndWatchState() throws {
        func frame(_ payload: String) throws -> HomeWatchStateRealtime.Frame {
            try JSONDecoder().decode(HomeWatchStateRealtime.Frame.self, from: Data(payload.utf8))
        }
        let admin = try frame(#"{"type":"event","channel":"user_settings","event":"user_settings.changed","data":{"scope":"default","key":"ui.title_art"}}"#)
        XCTAssertEqual(admin.setting(profileID: "a"), .uiTitleArt)
        XCTAssertFalse(admin.isWatchStateChange(profileID: "a"))
        let edit = try frame(#"{"type":"event","channel":"user_settings","event":"user_settings.changed","data":{"scope":"profile","profile_id":"a","key":"ui.disabled_library_ids"}}"#)
        XCTAssertNil(edit.setting(profileID: "b"))
        XCTAssertEqual(edit.setting(profileID: "a"), .uiDisabledLibraryIds)
        let wrong = try frame(#"{"type":"event","channel":"user_settings","event":"user_settings.changed","data":{"scope":"profile","key":"ui.title_art"}}"#)
        XCTAssertNil(wrong.setting(profileID: "a"))
        let watch = try frame(#"{"type":"event","channel":"user_state","event":"user_state.changed","data":{"profile_id":"a"}}"#)
        XCTAssertTrue(watch.isWatchStateChange(profileID: "a"))
        XCTAssertFalse(watch.isWatchStateChange(profileID: "b"))
        XCTAssertNil(watch.setting(profileID: "a"))
    }

    func testLiveTVFramesThatCanChangeAccess() throws {
        func changes(_ payload: String) throws -> Bool {
            try JSONDecoder().decode(HomeWatchStateRealtime.Frame.self, from: Data(payload.utf8)).isLiveTVChange
        }
        XCTAssertTrue(try changes(#"{"type":"snapshot","channel":"tv","data":{"lineup_revision":"a"}}"#))
        XCTAssertTrue(try changes(#"{"type":"snapshot","channel":"tv","data":null}"#))
        XCTAssertTrue(try changes(#"{"type":"event","channel":"tv","event":"tv.guide_changed","data":null}"#))
        XCTAssertTrue(try changes(
            #"{"type":"event","channel":"tv","event":"tv.collections_changed","data":{"lineup_revision":"a"}}"#))
        XCTAssertFalse(try changes(
            #"{"type":"event","channel":"tv","event":"tv.session_ended","data":{"session_id":"s"}}"#))
        XCTAssertFalse(try changes(#"{"type":"snapshot","channel":"user_state","data":null}"#))
    }

    func testChangesInvalidateDependentDataWithoutRestartingUnrelatedWork() {
        let library = SessionConfiguration.Changes(keys: [.uiDisabledLibraryIds], all: false)
        XCTAssertTrue(library.libraries && library.home)
        XCTAssertFalse(library.player)
        let subtitle = SessionConfiguration.Changes(keys: [.playbackSubtitleLanguage], all: false)
        XCTAssertTrue(subtitle.profile && subtitle.player)
        XCTAssertFalse(subtitle.home)
        XCTAssertTrue(SessionConfiguration.Changes(keys: [.tvOnScreenLogos], all: false).player)
        XCTAssertFalse(SessionConfiguration.Changes(keys: [.tvLastChannel], all: false).player)
        let metadata = SessionConfiguration.Changes(keys: [.catalogMetadataLanguage], all: false)
        XCTAssertTrue(metadata.metadata && metadata.home && metadata.profile)
        let gap = SessionConfiguration.Changes(keys: [], all: true)
        XCTAssertTrue(gap.libraries && gap.player && gap.spoilers && gap.theme && gap.overlays)
        XCTAssertFalse(gap.home)
        XCTAssertTrue(SessionConfiguration.Changes(keys: [.homeHideWatchedItems], all: true).home)
        XCTAssertFalse(SessionConfiguration.Changes(keys: [.uiAppLanguage], all: true).home)
    }
}
