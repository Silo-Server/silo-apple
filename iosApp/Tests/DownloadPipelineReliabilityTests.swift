import Foundation
import XCTest
@testable import Silo

/// Capping pipelines and transfers, starting each transfer exactly once,
/// retrying requests that never got an answer, and a transfer speed that
/// reflects what is moving now.
final class DownloadPipelineReliabilityTests: XCTestCase {
    private typealias Plan = DownloadManager.ReconnectPlan

    private func plan(
        _ status: LocalDownloadStatus,
        task: Int? = nil,
        taskBeforeRead: Int? = nil,
        live: Int? = nil,
        pausing: Bool = false,
        restartOwned: Bool = false
    ) -> Plan {
        DownloadManager.reconnectPlan(
            status: status,
            taskIdentifier: task,
            taskIdentifierBeforeRead: taskBeforeRead,
            liveTaskId: live,
            pausing: pausing,
            restartOwned: restartOwned
        )
    }

    // MARK: Queue

    func testOneDownloadAtATimeIncludingPreparationAndResumedTransfers() {
        var owners = DownloadRestartOwners()
        owners.retryScheduled("waiting", firesAt: Date())
        XCTAssertTrue(DownloadManager.canStartDownload(runningPipelines: owners.pipelineCount, transferring: 0))
        _ = owners.claimPipeline("preparing")
        XCTAssertFalse(DownloadManager.canStartDownload(runningPipelines: owners.pipelineCount, transferring: 0))
        XCTAssertFalse(DownloadManager.canStartDownload(runningPipelines: 0, transferring: 1))
        XCTAssertFalse(DownloadManager.canStartDownload(runningPipelines: 0, transferring: 3))
    }

    func testOtherProfilesRetainedBytesExcludeLoadedProfileAndCompletedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func store(_ profile: String) -> URL {
            DownloadFilePaths.storeFileURL(serverId: "server", localAccountId: "account", profileId: profile, root: root)
        }
        var file = DownloadStoreFile.empty
        file.records["paused"] = record(.paused, id: "paused", bytes: 800)
        file.records["queued"] = record(.queued, id: "queued", bytes: 250)
        file.records["queued"]?.resumeDataFilename = "resume.bin"
        file.records["other"] = record(.completed, id: "other", bytes: 50)
        let data = try JSONEncoder().encode(file)
        try data.write(to: store("a"))
        try data.write(to: store("b"))
        let loaded = store("b").deletingLastPathComponent()
        let disk = DownloadFilePaths.bytes(under: root)
        XCTAssertEqual(DownloadFilePaths.bytes(under: root, countingPartialsOutside: loaded), disk + 1_050)
    }

    private func record(
        _ status: LocalDownloadStatus, task: Int? = nil, id: String = "d1", bytes: Int64 = 0, age: TimeInterval = 0
    ) -> DownloadRecord {
        DownloadRecord(
            id: id, contentId: "c1", episodeId: nil, batchId: nil, mediaFileId: "0", format: "original",
            serverStatus: "ready", localStatus: status, fileSize: 1_000, bytesDownloaded: bytes,
            mediaFilename: nil, manifestFilename: nil, posterFilename: nil, backdropFilename: nil,
            logoFilename: nil, subtitleFilenames: [:], title: "Title", subtitle: nil, type: "movie",
            seriesId: nil, seriesTitle: nil, posterThumbhash: nil, container: nil, stableIdentity: nil,
            registeredAt: Date(timeIntervalSinceReferenceDate: 1_000 - age), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: task
        )
    }

    /// The server registers a season within one millisecond, so the times are
    /// equal and only the position tells the episodes apart (#1548).
    func testSeasonRegisteredAtOneInstantRunsInEpisodeOrder() {
        let ids = ["z", "m", "a", "k"]
        let season = ids.enumerated().map { index, id in
            var episode = record(.queued, id: id)
            episode.batchPosition = index
            return episode
        }
        let earlier = record(.queued, id: "zz-movie", age: 10)
        let sorted = (season.reversed() + [earlier]).sorted(by: DownloadManager.queuesBefore)
        XCTAssertEqual(sorted.map(\.id), ["zz-movie"] + ids)
    }

    func testMonitoredEpisodesRunInOrderOnceNumbered() {
        let sorted = [(2, 1), (1, 10), (1, 2)].map { season, number in
            var episode = record(.queued, id: "\(season)-\(number)")
            episode.seasonNumber = season
            episode.episodeNumber = number
            return episode
        }.sorted(by: DownloadManager.queuesBefore)
        XCTAssertEqual(sorted.map(\.id), ["1-2", "1-10", "2-1"])
    }

    /// A list the server answered before a cancel landed must not bring the
    /// download back, nor fail one created meanwhile.
    func testListAnswerIsIgnoredForEntriesChangedSinceItWasAsked() {
        let asked = ContinuousClock.now
        let changes = ["before": asked - .seconds(1), "meanwhile": asked + .milliseconds(200)]
        XCTAssertEqual(DownloadManager.changed(changes, since: asked), ["meanwhile"])
    }

    /// Retrying the same entry can only fail again once the server has given
    /// up on it (#1308); a transfer that broke off carries on.
    func testRetryAsksForANewDownloadOnlyWhenTheServerEndedTheOldOne() {
        func ended(_ error: String?) -> Bool {
            var failed = record(.failed)
            failed.lastError = error
            return DownloadManager.endedOnServer(failed)
        }
        XCTAssertTrue(ended("server_failed"))
        XCTAssertTrue(ended("removed_on_server"))
        XCTAssertFalse(ended("storage_full"))
        XCTAssertFalse(ended("size_mismatch"))
    }

    /// Without a partial file the transfer starts from zero, so what the last
    /// attempt had received must not make it look as if the rest still fits.
    func testOnlyAPartialFileCountsAsReceived() {
        var stopped = record(.queued, bytes: 800)
        XCTAssertEqual(stopped.resumableBytes, 0)
        stopped.resumeDataFilename = "resume.bin"
        XCTAssertEqual(stopped.resumableBytes, 800)
    }

    /// A full device can refuse the partial file itself.
    func testPartialFileCountsOnlyOnceItIsSaved() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func resumable(_ data: Data?, at url: URL) -> Int64 {
            var stopped = record(.downloading, bytes: 800)
            DownloadManager.keepPartialFile(data, at: url, for: &stopped)
            return stopped.resumableBytes
        }
        let file = folder.appendingPathComponent("resume.bin")
        XCTAssertEqual(resumable(nil, at: file), 0)
        XCTAssertEqual(resumable(Data([1]), at: folder.appendingPathComponent("missing/resume.bin")), 0)
        XCTAssertEqual(resumable(Data([1]), at: file), 800)
    }

    /// A manifest without a size says zero, which must not read as a file
    /// that needs no room.
    func testServerSizeStandsInForAManifestWithoutOne() {
        var queued = record(.queued)
        queued.fileSize = 5_000
        queued.expectedBytes = 0
        XCTAssertEqual(queued.transferBytes, 5_000)
        queued.expectedBytes = 4_000
        XCTAssertEqual(queued.transferBytes, 4_000)
    }

    func testReadySizeReplacesPreparingEstimateBeforeTheSpaceCheck() {
        let gb: Int64 = 1_000_000_000
        let space = DownloadSpace(total: 100 * gb, available: 13 * gb)
        var download = record(.preparing)
        download.serverStatus = "preparing"
        download.revision = 1
        download.fileSize = 12 * gb
        XCTAssertFalse(space.fits(expected: download.transferBytes))

        let ready = APIv2DownloadEntry(
            id: download.id, contentId: download.contentId, episodeId: nil, batchId: nil, deviceId: nil,
            mediaFileId: download.mediaFileId, fileSize: gb, kind: "movie", status: "ready", quality: "1mbps",
            effectiveQuality: "1mbps", deliveryFormat: "mp4", targetBitrateKbps: 1_000,
            revision: 1, createdAt: download.registeredAt, completedAt: nil, preparation: nil
        )
        DownloadManager.applyServerRow(ready, to: &download)
        XCTAssertEqual(download.localStatus, .queued)
        XCTAssertEqual(download.transferBytes, gb)
        XCTAssertTrue(space.fits(expected: download.transferBytes))

        download.localStatus = .paused
        DownloadManager.applyServerRow(ready, to: &download)
        XCTAssertEqual(download.localStatus, .paused)
        download.localStatus = .completed
        download.mediaFilename = "media.mp4"
        download.fileSize = gb - 1
        DownloadManager.applyServerRow(ready, to: &download)
        XCTAssertEqual(download.fileSize, gb - 1)
    }

    /// A smaller replacement must not wait for the room its predecessor needed.
    func testReplacedFileForgetsItsPredecessorsSize() {
        var replaced = record(.completed)
        replaced.fileSize = 5_000
        replaced.expectedBytes = 5_000
        DownloadManager.resetLocalAssets(on: &replaced, status: "ready")
        XCTAssertEqual(replaced.localStatus, .queued)
        XCTAssertEqual(replaced.transferBytes, 0)
    }

    /// A device that keeps refusing a file it reports room for isn't asked
    /// again each time Silo opens.
    func testFullStorageRestartsUntilItsRetriesAreUsedUp() {
        func restarts(_ error: String, retries: Int) -> Bool {
            var failed = record(.failed)
            failed.lastError = error
            failed.retryCount = retries
            return DownloadManager.restartsAfterFullStorage(failed)
        }
        XCTAssertTrue(restarts("storage_full", retries: 0))
        XCTAssertFalse(restarts("storage_full", retries: 4))
        XCTAssertFalse(restarts("server_failed", retries: 0))
    }

    func testInProgressListLeadsWithWhatIsTransferring() {
        let sorted = DownloadManager.sortedByActivity([
            record(.queued, id: "queued-old", age: 50),
            record(.paused, id: "paused", age: 40),
            record(.queued, id: "queued-new", age: 1),
            record(.downloading, task: 2, id: "handed-off", age: 5),
            record(.preparing, id: "preparing", age: 30),
            record(.downloading, task: 1, id: "moving", bytes: 500, age: 10),
            record(.fetchingAssets, id: "fetching", age: 20),
        ])
        XCTAssertEqual(sorted.map(\.id),
            ["moving", "fetching", "handed-off", "preparing", "queued-old", "queued-new", "paused"])
    }

    func testRecordsLeftMidPipelineGoBackInTheQueueWhenTheStoreLoads() {
        XCTAssertTrue(DownloadManager.isOrphaned(record(.fetchingAssets)))
        // Was waiting to restart; the retry didn't survive the process.
        XCTAssertTrue(DownloadManager.isOrphaned(record(.downloading)))
        // Reconnect decides whether this task still runs.
        XCTAssertFalse(DownloadManager.isOrphaned(record(.downloading, task: 4)))
        XCTAssertFalse(DownloadManager.isOrphaned(record(.queued)))
        XCTAssertFalse(DownloadManager.isOrphaned(record(.paused)))
    }

    // MARK: Transfer failures

    func testClosingSiloFromTheAppSwitcherResumesWithoutUsingARetry() {
        XCTAssertEqual(DownloadManager.mediaFailureAction(statusCode: nil, retryCount: 4, message: "cancelled", cause: .forceQuit),
            .retry(keepResumeData: true, refreshToken: false))
    }

    /// It starts again once there is room, but not forever on a device that
    /// reports room and then refuses the file.
    func testFullStorageWaitsForRoom() {
        func action(_ retries: Int) -> DownloadManager.MediaFailureAction {
            DownloadManager.mediaFailureAction(statusCode: nil, retryCount: retries, message: "write", cause: .storageFull)
        }
        XCTAssertEqual(action(0), .waitForSpace)
        XCTAssertEqual(action(4), .fail("storage_full"))
        XCTAssertTrue(DownloadSessionDelegate.isOutOfSpace(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)))
        XCTAssertTrue(DownloadSessionDelegate.isOutOfSpace(URLError(.cannotWriteToFile,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])))
        // A write failure alone could be anything; it gets the usual retries.
        XCTAssertFalse(DownloadSessionDelegate.isOutOfSpace(URLError(.cannotWriteToFile)))
        XCTAssertTrue(DownloadSessionDelegate.isOutOfSpace(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])))
        XCTAssertFalse(DownloadSessionDelegate.isOutOfSpace(URLError(.networkConnectionLost)))
    }

    // MARK: Restart ownership

    func testSupersededPipelineCanNeitherStartNorReleaseTheRecord() {
        var owners = DownloadRestartOwners()
        let first = owners.claimPipeline("d1")
        let second = owners.claimPipeline("d1")
        XCTAssertFalse(owners.ownsPipeline("d1", first))
        // The first pipeline finishing must not free the record from the second.
        owners.releasePipeline("d1", first)
        XCTAssertTrue(owners.ownsPipeline("d1", second))
        XCTAssertTrue(owners.ownsRestart("d1"))
        owners.releasePipeline("d1", second)
        XCTAssertFalse(owners.ownsRestart("d1"))
    }

    func testAbandonedPipelineLosesTheRecord() {
        var owners = DownloadRestartOwners()
        let token = owners.claimPipeline("d1")
        owners.abandonPipeline("d1")
        XCTAssertFalse(owners.ownsPipeline("d1", token))
        XCTAssertFalse(owners.ownsRestart("d1"))
    }

    func testScheduledRetryOwnsTheRestartUntilItEnds() {
        var owners = DownloadRestartOwners()
        owners.retryScheduled("d1", firesAt: Date())
        XCTAssertTrue(owners.ownsRestart("d1"))
        XCTAssertFalse(owners.hasPipeline("d1"))
        owners.retryEnded("d1")
        XCTAssertFalse(owners.ownsRestart("d1"))
    }

    func testBackgroundWakeWaitsForPipelinesAndRetriesDueBeforeItsDeadline() {
        let now = Date()
        var owners = DownloadRestartOwners()
        XCTAssertFalse(owners.handoffPending(by: now.addingTimeInterval(20)))
        owners.retryScheduled("d1", firesAt: now.addingTimeInterval(40))
        XCTAssertFalse(owners.handoffPending(by: now.addingTimeInterval(20)))
        owners.retryScheduled("d2", firesAt: now.addingTimeInterval(10))
        XCTAssertTrue(owners.handoffPending(by: now.addingTimeInterval(20)))
        owners.retryEnded("d2")
        _ = owners.claimPipeline("d3")
        XCTAssertTrue(owners.handoffPending(by: now))
    }

    // MARK: Reconnect

    func testPipelineStillRunningInThisProcessIsNotStartedAgain() {
        XCTAssertEqual(plan(.fetchingAssets, restartOwned: true), Plan(taskIdentifier: nil, requeue: false))
        // After a relaunch nothing owns it, so it starts again.
        XCTAssertEqual(plan(.fetchingAssets), Plan(taskIdentifier: nil, requeue: true))
    }

    func testTransferStartedDuringTheLiveTaskReadIsKept() {
        // The read can't see a task created after it began.
        XCTAssertEqual(plan(.downloading, task: 7, taskBeforeRead: nil), Plan(taskIdentifier: 7, requeue: false))
        XCTAssertEqual(plan(.downloading, task: 7, taskBeforeRead: 3, live: 3), Plan(taskIdentifier: 7, requeue: false))
    }

    func testLostTransferIsDroppedAndStartedAgain() {
        XCTAssertEqual(plan(.downloading, task: 3, taskBeforeRead: 3), Plan(taskIdentifier: nil, requeue: true))
        XCTAssertEqual(plan(.downloading, task: 3, taskBeforeRead: 3, live: 3), Plan(taskIdentifier: 3, requeue: false))
        // The live task this scope owns for the record replaces a stale id.
        XCTAssertEqual(plan(.downloading, task: 3, taskBeforeRead: 3, live: 5), Plan(taskIdentifier: 5, requeue: false))
    }

    func testRetryWaitingOutItsBackOffKeepsTheRecord() {
        XCTAssertEqual(plan(.downloading, restartOwned: true), Plan(taskIdentifier: nil, requeue: false))
        XCTAssertEqual(plan(.downloading), Plan(taskIdentifier: nil, requeue: true))
    }

    func testPauseRoundTripKeepsItsTask() {
        XCTAssertEqual(plan(.paused, task: 3, taskBeforeRead: 3, pausing: true),
            Plan(taskIdentifier: 3, requeue: false))
        XCTAssertEqual(plan(.paused, task: 3, taskBeforeRead: 3), Plan(taskIdentifier: nil, requeue: false))
        // A paused record whose task still runs keeps it, so resuming cancels
        // that task before starting another.
        XCTAssertEqual(plan(.paused, task: 3, taskBeforeRead: 3, live: 3), Plan(taskIdentifier: 3, requeue: false))
    }

    // MARK: Pipeline failures

    func testRequestWithoutAnAnswerIsRetried() {
        XCTAssertTrue(DownloadManager.isTransientPipelineFailure(HTTPError.network(underlying: URLError(.networkConnectionLost))))
        XCTAssertTrue(DownloadManager.isTransientPipelineFailure(HTTPError.network(underlying: URLError(.timedOut))))
        XCTAssertTrue(DownloadManager.isTransientPipelineFailure(URLError(.notConnectedToInternet)))
        XCTAssertFalse(DownloadManager.isTransientPipelineFailure(HTTPError.network(underlying: URLError(.cancelled))))
        XCTAssertFalse(DownloadManager.isTransientPipelineFailure(APIv2Error.httpStatus(500)))
        XCTAssertFalse(DownloadManager.isTransientPipelineFailure(HTTPError.requestIdentityChanged))
    }

    // MARK: Transfer rate

    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func sample(_ bytes: Int64, at seconds: TimeInterval) -> DownloadManager.TransferRateSample {
        DownloadManager.TransferRateSample(bytes: bytes, at: start.addingTimeInterval(seconds))
    }

    func testRateComesFromBytesMovedSinceTheLastSample() throws {
        let first = DownloadManager.nextTransferRate(sample: sample(0, at: 0), rate: nil,
            bytes: 10_000_000, now: start.addingTimeInterval(1))
        XCTAssertEqual(try XCTUnwrap(first.rate), 10_000_000, accuracy: 1)
        XCTAssertEqual(first.sample, sample(10_000_000, at: 1))
    }

    func testRateStartsOverAfterAGap() {
        // 60 MB over a 30 s suspension would read as 2 MB/s whatever the
        // transfer is doing now.
        let next = DownloadManager.nextTransferRate(sample: sample(0, at: 0), rate: 20_000_000,
            bytes: 60_000_000, now: start.addingTimeInterval(30))
        XCTAssertNil(next.rate)
        XCTAssertEqual(next.sample, sample(60_000_000, at: 30))
    }

    func testRateResetsWhenAResumeReportsFewerBytes() {
        let next = DownloadManager.nextTransferRate(sample: sample(50_000_000, at: 0), rate: 8_000_000,
            bytes: 1_000_000, now: start.addingTimeInterval(1))
        XCTAssertNil(next.rate)
    }

    func testCallbacksCloserThanTheSampleIntervalKeepTheWindow() {
        let next = DownloadManager.nextTransferRate(sample: sample(0, at: 0), rate: 5_000_000,
            bytes: 1_000_000, now: start.addingTimeInterval(0.1))
        XCTAssertEqual(next.sample, sample(0, at: 0))
        XCTAssertEqual(next.rate, 5_000_000)
    }

    func testRetriesResetOnlyOnceATransferPassesItsFailedPeak() {
        let mib: Int64 = 1 << 20
        // An attempt failed at 100 MiB; the next one moves 2 MiB per sample.
        var state = (retryCount: 4, furthest: 100 * mib)
        var written = 100 * mib
        for _ in 0..<4 {
            written += 2 * mib
            state = DownloadManager.recoveryProgress(retryCount: state.retryCount, furthest: state.furthest, written: written)
        }
        XCTAssertEqual(state.retryCount, 4, "8 MiB past the peak isn't recovery yet")
        XCTAssertEqual(state.furthest, 100 * mib)
        written += 2 * mib
        state = DownloadManager.recoveryProgress(retryCount: state.retryCount, furthest: state.furthest, written: written)
        XCTAssertEqual(state.retryCount, 0)
        XCTAssertEqual(state.furthest, written)
    }

    func testRestartFromZeroKeepsItsRetriesUntilItPassesThePeak() {
        let mib: Int64 = 1 << 20
        let state = DownloadManager.recoveryProgress(retryCount: 2, furthest: 500 * mib, written: 400 * mib)
        XCTAssertEqual(state.retryCount, 2)
        XCTAssertEqual(state.furthest, 500 * mib)
    }
}
