import XCTest
@testable import Silo

/// A detail page that stays open while another device plays must offer and
/// resume from the server's newer position, not the page's snapshot.
final class DetailResumeStateTests: XCTestCase {

    private struct FetchFailure: Error {}

    /// Builds watch state the way `watchDetail` does: the server's
    /// snake_case `user_data` through the production decoder and projection.
    private func userData(position: Double?, duration: Double? = 2700) throws -> LeafItemUserData {
        var object: [String: Any] = [
            "played": false, "watched_count": 0, "unplayed_count": 1, "in_progress_count": 0,
        ]
        if let position { object["position_seconds"] = position }
        if let duration { object["duration_seconds"] = duration }
        let data = try JSONSerialization.data(withJSONObject: object)
        let wire = try HTTPClient.makeJSONDecoder().decode(APIv2CatalogRead.WatchRollup.self, from: data)
        return try LeafItemUserData(catalog: wire)
    }

    // MARK: - resumePosition(cached:)

    func testServerPositionWinsOverStaleSnapshot() throws {
        let cached = try userData(position: 307)
        let state = DetailResumeState.refreshed(try userData(position: 1210))
        XCTAssertEqual(state.resumePosition(cached: cached), 1210)
    }

    func testServerWithoutProgressSuppressesStaleResume() throws {
        let cached = try userData(position: 307)
        XCTAssertNil(DetailResumeState.refreshed(nil).resumePosition(cached: cached))
        XCTAssertNil(
            DetailResumeState.refreshed(try userData(position: nil)).resumePosition(cached: cached)
        )
    }

    func testServerProgressOffersResumeWhenSnapshotHadNone() throws {
        let state = DetailResumeState.refreshed(try userData(position: 1210))
        XCTAssertEqual(state.resumePosition(cached: nil), 1210)
    }

    func testServerPositionNearEndIsNotOffered() throws {
        let cached = try userData(position: 307)
        let state = DetailResumeState.refreshed(try userData(position: 2698, duration: 2700))
        XCTAssertNil(state.resumePosition(cached: cached))
    }

    func testUnavailableFallsBackToSnapshot() throws {
        let cached = try userData(position: 307)
        XCTAssertEqual(DetailResumeState.unavailable.resumePosition(cached: cached), 307)
        XCTAssertNil(DetailResumeState.unavailable.resumePosition(cached: nil))
    }

    #if os(tvOS)
    @MainActor
    func testTVPlayUsesFreshProgressButNeverAnotherEpisodesVersionOrTracks() throws {
        let source = try JSONDecoder().decode(ItemDetail.self, from: Data("""
        {"contentId":"first","type":"episode","title":"Test","versions":[{"fileId":42,"resolution":"1080p"}]}
        """.utf8))
        let cached = try userData(position: 300)
        let fresh = try userData(position: 950)
        func press(_ id: String, fromStart: Bool = false) -> TVDetailPlayback {
            TVDetailPlayback(
                contentId: id, libraryId: 4, source: source,
                selection: DetailPlaybackSelection(versionFileId: 42, audioTrackIndex: 1, subtitleTrackIndex: -1),
                pinnedFileId: 42, startFromBeginning: fromStart, cached: cached, quality: "auto"
            )
        }
        let resumed = press("first").start(using: .refreshed(fresh))
        XCTAssertEqual(resumed.fileId, 42)
        XCTAssertEqual(resumed.audioTrackIndex, 1)
        XCTAssertEqual(resumed.subtitleTrackIndex, -1)
        XCTAssertEqual(resumed.resumePosition, 950)
        XCTAssertNil(press("first").start(using: .refreshed(nil)).resumePosition)
        XCTAssertEqual(press("first").start(using: .unavailable).resumePosition, 300)
        XCTAssertNil(press("first", fromStart: true).start(using: .refreshed(fresh)).resumePosition)
        XCTAssertEqual(press("second").start(using: .refreshed(fresh)), .unresolved(resumePosition: 950))
    }
    #endif

    // MARK: - load

    func testLoadReturnsFetchedWatchState() async throws {
        let fresh = try userData(position: 1210)
        let state = await DetailResumeState.load { fresh }
        XCTAssertEqual(state, .refreshed(fresh))
    }

    func testLoadKeepsServerAnswerOfNoWatchState() async {
        let state = await DetailResumeState.load { nil }
        XCTAssertEqual(state, .refreshed(nil))
    }

    func testLoadMapsFailureToUnavailable() async {
        let state = await DetailResumeState.load { throw FetchFailure() }
        XCTAssertEqual(state, .unavailable)
    }

    func testATimedOutLoadCancelsItsFetch() async throws {
        let fresh = try userData(position: 1210)
        let cancelled = expectation(description: "the stalled fetch is cancelled")
        let state = await DetailResumeState.load(timeout: .milliseconds(50)) {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancelled.fulfill()
                throw error
            }
            return fresh
        }
        XCTAssertEqual(state, .unavailable)
        await fulfillment(of: [cancelled], timeout: 5)
    }

    func testLoadTimesOutWhenFetchIgnoresCancellation() async throws {
        let fresh = try userData(position: 1210)
        let started = ContinuousClock.now
        let state = await DetailResumeState.load(timeout: .milliseconds(50)) {
            // Joining an unstructured task, as a shared token-refresh flight
            // does, keeps the fetch waiting after it is cancelled.
            await Task { try? await Task.sleep(for: .seconds(5)) }.value
            return fresh
        }
        XCTAssertEqual(state, .unavailable)
        // The fallback arrives on time instead of after the stray fetch.
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }

    func testCancellingTheCallerReturnsUnavailableWithoutWaitingForFetch() async {
        let started = ContinuousClock.now
        let lookup = Task {
            await DetailResumeState.load(timeout: .seconds(30)) {
                await Task { try? await Task.sleep(for: .seconds(5)) }.value
                return nil
            }
        }
        lookup.cancel()
        let state = await lookup.value
        XCTAssertEqual(state, .unavailable)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
    }
}
