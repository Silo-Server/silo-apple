import Foundation
import XCTest
@testable import Silo

/// A season shows as one download with one bar, whatever its episodes are
/// doing.
final class DownloadUnitTests: XCTestCase {
    private func episode(
        _ number: Int, _ status: LocalDownloadStatus, season: Int = 1, batch: String? = "b1",
        converted: Bool = false, done: Double = 0, conversion: Double? = nil
    ) -> DownloadRecord {
        var record = DownloadRecord(
            id: "s\(season)e\(number)", contentId: "series", episodeId: "ep-\(season)-\(number)", batchId: batch,
            mediaFileId: "1", format: "original", serverStatus: status == .preparing ? "preparing" : "ready",
            localStatus: status, fileSize: 1_000, bytesDownloaded: Int64(done * 1_000),
            mediaFilename: nil, manifestFilename: nil, posterFilename: nil, backdropFilename: nil,
            logoFilename: nil, subtitleFilenames: [:], title: "Episode", subtitle: nil, type: "episode",
            seriesId: "series", posterThumbhash: nil, container: nil, stableIdentity: nil,
            registeredAt: Date(timeIntervalSinceReferenceDate: 1_000), downloadedAt: nil, lastError: nil,
            retryCount: 0, taskIdentifier: nil
        )
        record.waitedForConversion = converted
        record.seasonNumber = season
        record.episodeNumber = number
        record.batchPosition = season * 100 + number
        record.preparation = conversion.map {
            DownloadPreparation(state: "running", queuePosition: nil, progress: $0, remainingSeconds: nil)
        }
        return record
    }

    private func units(_ records: [DownloadRecord]) -> [DownloadUnit] {
        DownloadUnit.units(from: records, progress: DownloadProgress.fraction)
    }

    // MARK: Progress

    func testConvertedFileFillsOneBarFromConversionToTransfer() {
        let steps = [
            episode(1, .preparing, converted: true),
            episode(1, .preparing, converted: true, conversion: 0.5),
            episode(1, .queued, converted: true),
            episode(1, .downloading, converted: true, done: 0.5),
            episode(1, .completed, converted: true),
        ].map(DownloadProgress.fraction)
        XCTAssertEqual(steps[0], 0)
        XCTAssertEqual(steps[1], 0.2, accuracy: 0.001)
        XCTAssertEqual(steps[2], 0.4, accuracy: 0.001)
        XCTAssertEqual(steps[3], 0.7, accuracy: 0.001)
        XCTAssertEqual(steps[4], 1)
    }

    /// An original, or a file the server had already converted.
    func testFileThatWasReadyUsesTheWholeBarForItsTransfer() {
        XCTAssertEqual(DownloadProgress.fraction(of: episode(1, .downloading, done: 0.5)), 0.5, accuracy: 0.001)
    }

    /// Paused while the server still converts it: the bar stays put.
    func testPausingAConversionKeepsItsProgress() {
        var paused = episode(1, .preparing, converted: true, conversion: 0.5)
        paused.localStatus = .paused
        XCTAssertEqual(DownloadProgress.fraction(of: paused), 0.2, accuracy: 0.001)
    }

    // MARK: Grouping

    func testSeasonIsOneUnitInEpisodeOrderAndKeepsFinishedEpisodes() throws {
        let unit = try XCTUnwrap(units([
            episode(3, .queued), episode(1, .completed), episode(2, .downloading, done: 0.5), episode(4, .queued),
        ]).first)
        XCTAssertEqual(unit.records.map(\.episodeNumber), [1, 2, 3, 4])
        XCTAssertEqual(unit.readyCount, 1)
        XCTAssertEqual(unit.fraction, 1.5 / 4, accuracy: 0.001)
        XCTAssertEqual(unit.seasonNumber, 1)
    }

    /// Episodes saved by an earlier request are not progress on this one.
    func testEpisodesFromAnEarlierRequestAreNotCounted() throws {
        let unit = try XCTUnwrap(units([
            episode(1, .completed, batch: "old"), episode(2, .completed, batch: nil), episode(3, .queued),
        ]).first)
        XCTAssertEqual(unit.records.map(\.episodeNumber), [3])
    }

    func testFinishedSeasonIsNoLongerListed() {
        XCTAssertTrue(units([episode(1, .completed), episode(2, .completed)]).isEmpty)
    }

    func testFailedEpisodeStaysWithItsSeason() throws {
        let all = units([episode(1, .failed), episode(2, .downloading, done: 0.1)])
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].failed.map(\.episodeNumber), [1])
        XCTAssertEqual(all[0].active.map(\.episodeNumber), [2])
    }

    func testPercentNeverClaimsNothingOrEverythingEarly() throws {
        XCTAssertEqual(try XCTUnwrap(units([episode(1, .queued)]).first).percent, 1)
        XCTAssertEqual(try XCTUnwrap(units([episode(1, .downloading, done: 0.999)]).first).percent, 99)
    }
}
