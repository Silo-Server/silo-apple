#if !os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// Wi-Fi Only and the storage limit stop a running transfer for its resume
/// data and queue it again. Whatever else happens to the download before the
/// data arrives, neither the download nor what it has may be lost.
@MainActor
final class DownloadRequeueTests: DownloadScopeTestCase {
    private var downloads: DownloadManager { .shared }
    private let partial = Data("what the transfer had".utf8)

    /// Wi-Fi Only turned on and off again asks twice, but a task hands over
    /// its data once.
    func testAStoppedTransferIsQueuedWithWhatItHas() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            downloads.requeueTransfer(id: transfer.id)
            XCTAssertEqual(record(transfer)?.localStatus, .downloading)
            // Task numbers repeat, so another owner's can be the same.
            let other = DownloadTaskTag(serverId: transfer.tag.serverId, localAccountId: accountB, profileId: profileOne,
                                        downloadId: transfer.id)
            downloads.handleSessionEvent(.failed(
                DownloadTaskRef(taskId: transfer.ref.taskId, tag: other, requestURL: nil, requestProfileId: nil),
                statusCode: nil, resumeData: Data("another download's".utf8), message: "cancelled", cause: .other))
            end(transfer, resumeData: partial)
            await stopped(transfer)
            assertQueuedWithItsData(transfer)
            XCTAssertEqual(record(transfer)?.retryCount, 0, "stopping it is not a failure")
        }
    }

    func testATransferWithNothingToKeepIsQueuedAgain() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            end(transfer, resumeData: nil)
            await stopped(transfer)
            XCTAssertEqual(record(transfer)?.localStatus, .queued)
            XCTAssertNil(record(transfer)?.resumeDataFilename)
        }
    }

    /// A task that was long gone sends no last event. The download may not
    /// hold up the queue for it.
    func testAStopThatHearsNothingQueuesItAgain() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            await stopped(transfer)
            XCTAssertEqual(record(transfer)?.localStatus, .queued)
        }
    }

    /// A transfer that outlived its use may still be named by the record.
    func testAFinishedDownloadCannotFail() async throws {
        try await withRunningTransfer { transfer in
            var finished = try XCTUnwrap(record(transfer))
            finished.localStatus = .completed
            finished.mediaFilename = "media.mp4"
            try await open(profileTwo, transfer)
            await save(finished, transfer)
            try await open(profileOne, transfer)
            for (statusCode, cause) in [(404, .other), (nil, .storageFull)] as [(Int?, DownloadFailureCause)] {
                downloads.handleSessionEvent(.failed(
                    transfer.ref, statusCode: statusCode, resumeData: nil, message: "failed", cause: cause))
                XCTAssertEqual(record(transfer)?.localStatus, .completed)
                XCTAssertEqual(record(transfer)?.mediaFilename, "media.mp4")
            }
        }
    }

    /// An earlier version could leave data of a transfer it had replaced.
    func testDataOfAnEarlierTaskIsNotUsed() async throws {
        try await withRunningTransfer { transfer in
            let stale = DownloadFilePaths.fileURLForWriting(
                serverId: transfer.tag.serverId, localAccountId: transfer.tag.localAccountId,
                profileId: transfer.tag.profileId, downloadId: transfer.id, filename: "resume.bin")
            try Data("an earlier transfer's".utf8).write(to: stale)
            try await open(profileTwo, transfer)
            try await open(profileOne, transfer)
            XCTAssertNil(record(transfer)?.resumeDataFilename)
            downloads.requeueTransfer(id: transfer.id)
            end(transfer, resumeData: nil)
            await stopped(transfer)
            XCTAssertEqual(record(transfer)?.localStatus, .queued)
            XCTAssertNil(record(transfer)?.resumeDataFilename)
        }
    }

    func testATransferThatFinishesAsItIsStoppedIsKept() async throws {
        for pausing in [false, true] {
            try await withRunningTransfer { transfer in
                stop(transfer, pausing: pausing)
                let parked = try park(transfer)
                downloads.handleSessionEvent(.finished(transfer.ref, fileURL: parked))
                await stopped(transfer)
                try await Task.sleep(for: .milliseconds(300))
                try assertCompleted(transfer)
            }
        }
    }

    /// The file is in place before anything else hears of it, or takes it in.
    func testAFinishedFileWaitingForItsRecordIsNotQueuedOver() async throws {
        try await withRunningTransfer { transfer in
            let parked = try park(transfer)
            downloads.requeueTransfer(id: transfer.id)
            end(transfer, resumeData: nil)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(record(transfer)?.localStatus, .downloading)
            downloads.handleSessionEvent(.finished(transfer.ref, fileURL: parked))
            try assertCompleted(transfer)
        }
    }

    /// Its last event can take seconds. Queued before that, the record would
    /// take neither the file nor the data.
    func testALateLastEventStillCounts() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            try await Task.sleep(for: .seconds(4))
            XCTAssertEqual(record(transfer)?.taskIdentifier, transfer.ref.taskId)
            let parked = try park(transfer)
            downloads.handleSessionEvent(.finished(transfer.ref, fileURL: parked))
            try assertCompleted(transfer)
        }
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            try await Task.sleep(for: .seconds(4))
            end(transfer, resumeData: partial)
            await stopped(transfer)
            assertQueuedWithItsData(transfer)
        }
    }

    /// While another profile's store loads, this one is still in memory but no
    /// longer the open one. A finish at any moment of that must keep its file.
    func testATransferThatFinishesWhileAnotherProfileOpensIsKept() async throws {
        for turns in 0..<12 {
            try await withRunningTransfer { transfer in
                downloads.requeueTransfer(id: transfer.id)
                let opening = Task { try await open(profileTwo, transfer) }
                for _ in 0..<turns { await Task.yield() }
                let parked = try park(transfer)
                downloads.handleSessionEvent(.finished(transfer.ref, fileURL: parked))
                try await opening.value
                try await Task.sleep(for: .milliseconds(200))
                try await open(profileOne, transfer)
                try assertCompleted(transfer, "after \(turns) turns")
            }
        }
    }

    func testAPauseMeanwhileKeepsItPausedAndAResumeQueuesIt() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            downloads.pauseDownload(id: transfer.id)
            end(transfer, resumeData: partial)
            await stopped(transfer)
            XCTAssertEqual(record(transfer)?.localStatus, .paused)
            downloads.resumeDownload(id: transfer.id)
            assertQueuedWithItsData(transfer)
            // Tapped as it went back in the queue.
            downloads.pauseDownload(id: transfer.id)
            XCTAssertEqual(record(transfer)?.localStatus, .paused)
            XCTAssertEqual(savedData(transfer), partial)
        }
        try await withRunningTransfer { transfer in
            downloads.pauseDownload(id: transfer.id)
            downloads.resumeDownload(id: transfer.id)
            end(transfer, resumeData: partial)
            await stopped(transfer)
            assertQueuedWithItsData(transfer)
        }
    }

    func testDeletingItMeanwhileLeavesNothing() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            downloads.deleteDownload(id: transfer.id)
            end(transfer, resumeData: partial)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNil(record(transfer))
            XCTAssertNil(savedData(transfer))
        }
    }

    func testSigningOutMeanwhileLeavesNothing() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            await downloads.deleteAllDownloads(forAccount: transfer.tag.localAccountId, serverId: transfer.tag.serverId)
            end(transfer, resumeData: partial)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertNil(savedData(transfer))
        }
    }

    /// The data can arrive while the other profile is open, or once its own
    /// is open again.
    func testOpeningAnotherProfileMeanwhileLosesNothing() async throws {
        for pausing in [false, true] {
            for endsAway in [true, false] {
                try await withRunningTransfer { transfer in
                    let label = "pausing: \(pausing), ends away: \(endsAway)"
                    stop(transfer, pausing: pausing)
                    try await open(profileTwo, transfer)
                    XCTAssertNil(record(transfer), label)
                    if endsAway {
                        end(transfer, resumeData: partial)
                        try await Task.sleep(for: .milliseconds(500))
                    }
                    try await open(profileOne, transfer)
                    // One that ended away holds no slot from the start.
                    if endsAway {
                        XCTAssertNil(record(transfer)?.taskIdentifier, label)
                    } else {
                        end(transfer, resumeData: partial)
                        await stopped(transfer)
                    }
                    XCTAssertEqual(record(transfer)?.localStatus, pausing ? .paused : .queued, label)
                    XCTAssertNotNil(record(transfer)?.resumeDataFilename, label)
                    XCTAssertEqual(savedData(transfer), partial, label)
                }
            }
        }
    }

    func testOneStoppedAwayWithNothingToKeepIsQueuedToo() async throws {
        try await withRunningTransfer { transfer in
            downloads.requeueTransfer(id: transfer.id)
            try await open(profileTwo, transfer)
            end(transfer, resumeData: nil)
            try await Task.sleep(for: .milliseconds(500))
            try await open(profileOne, transfer)
            XCTAssertEqual(record(transfer)?.localStatus, .queued)
            XCTAssertNil(record(transfer)?.taskIdentifier)
            XCTAssertNil(record(transfer)?.resumeDataFilename)
        }
    }

    // MARK: Background wakes

    func testEachSessionsHandlerRunsOnceWhicheverComesFirst() {
        for handlerFirst in [true, false] {
            var events = BackgroundEventHandlers()
            var calls: [String] = []
            // Two wakes, the second for the same sessions again.
            for session in ["any network", "wifi", "any network", "wifi"] {
                let handler = { calls.append(session) }
                if handlerFirst {
                    XCTAssertFalse(events.store(handler, forSession: session))
                    XCTAssertTrue(events.delivered(session: session))
                } else {
                    XCTAssertFalse(events.delivered(session: session))
                    XCTAssertTrue(events.store(handler, forSession: session))
                }
                events.take(forSession: session).forEach { $0() }
                XCTAssertTrue(events.take(forSession: session).isEmpty)
            }
            XCTAssertEqual(calls, ["any network", "wifi", "any network", "wifi"])
        }
    }

    // MARK: Fixture

    private struct Transfer {
        let tag: DownloadTaskTag
        let ref: DownloadTaskRef
        var id: String { tag.downloadId }
    }

    /// A store with one download that names a running task. The task itself
    /// isn't there, so nothing but `end` tells the manager how it ended. The
    /// file is larger than the storage limit, which keeps it queued.
    private func withRunningTransfer(_ body: (Transfer) async throws -> Void) async throws {
        try await withLoadedScope(contentId: "movie-1", includePlaybackData: false) { serverId, record in
            let limit = DownloadSettings.shared.deviceStorageGB
            defer { DownloadSettings.shared.deviceStorageGB = limit }
            let tag = DownloadTaskTag(serverId: serverId, localAccountId: accountA, profileId: profileOne, downloadId: record.id)
            let transfer = Transfer(tag: tag, ref: DownloadTaskRef(taskId: 4_000_001, tag: tag, requestURL: nil, requestProfileId: nil))
            var running = record
            running.localStatus = .downloading
            running.mediaFilename = nil
            running.manifestFilename = nil
            running.posterFilename = nil
            running.downloadedAt = nil
            running.fileSize = 2 * DownloadSettings.bytesPerGB
            running.taskIdentifier = transfer.ref.taskId
            try await open(profileTwo, transfer)
            await save(running, transfer)
            try await open(profileOne, transfer)
            XCTAssertEqual(self.record(transfer)?.taskIdentifier, transfer.ref.taskId)
            DownloadSettings.shared.deviceStorageGB = 1
            try await body(transfer)
        }
    }

    /// Replaces the store of the transfer's profile, which may not be open.
    private func save(_ record: DownloadRecord, _ transfer: Transfer) async {
        var file = DownloadStoreFile.empty
        file.taskSessionIdentifier = DownloadSessionDelegate.sessionIdentifier
        file.records[record.id] = record
        await DownloadStore.shared.save(file, serverId: transfer.tag.serverId, localAccountId: transfer.tag.localAccountId,
                                        profileId: transfer.tag.profileId)
    }

    private func open(_ profileId: String, _ transfer: Transfer) async throws {
        try setSelection(serverId: transfer.tag.serverId, localAccountId: transfer.tag.localAccountId, profileId: profileId)
        let opened = await downloads.activateScopeIfNeeded()
        XCTAssertTrue(opened)
    }

    private func stop(_ transfer: Transfer, pausing: Bool) {
        if pausing {
            downloads.pauseDownload(id: transfer.id)
        } else {
            downloads.requeueTransfer(id: transfer.id)
        }
    }

    private func end(_ transfer: Transfer, resumeData: Data?) {
        downloads.handleSessionEvent(
            .failed(transfer.ref, statusCode: nil, resumeData: resumeData, message: "cancelled", cause: .other))
    }

    private func record(_ transfer: Transfer) -> DownloadRecord? { downloads.record(id: transfer.id) }

    private func stopped(_ transfer: Transfer) async {
        for _ in 0..<150 where record(transfer)?.taskIdentifier != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(record(transfer)?.taskIdentifier)
    }

    /// The stopped task's own file, unless another is named.
    private func savedData(_ transfer: Transfer, _ filename: String? = nil) -> Data? {
        try? Data(contentsOf: DownloadFilePaths.fileURL(
            serverId: transfer.tag.serverId, localAccountId: transfer.tag.localAccountId, profileId: transfer.tag.profileId,
            downloadId: transfer.id, filename: filename ?? "resume-\(transfer.ref.taskId).bin"))
    }

    private func assertQueuedWithItsData(_ transfer: Transfer, line: UInt = #line) {
        XCTAssertEqual(record(transfer)?.localStatus, .queued, line: line)
        XCTAssertEqual(savedData(transfer, record(transfer)?.resumeDataFilename), partial, line: line)
    }

    /// Puts a finished file where the session's delegate leaves it.
    private func park(_ transfer: Transfer) throws -> URL {
        let parked = DownloadFilePaths.finishedTransferURL(for: transfer.tag)
        try FileManager.default.createDirectory(at: parked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("the whole file".utf8).write(to: parked)
        return parked
    }

    private func assertCompleted(_ transfer: Transfer, _ label: String = "", line: UInt = #line) throws {
        let finished = try XCTUnwrap(record(transfer), label, line: line)
        XCTAssertEqual(finished.localStatus, .completed, label, line: line)
        let filename = try XCTUnwrap(finished.mediaFilename, label, line: line)
        let media = try XCTUnwrap(downloads.absoluteFileURL(for: finished, filename: filename), label, line: line)
        XCTAssertEqual(try Data(contentsOf: media), Data("the whole file".utf8), label, line: line)
    }
}
#endif
