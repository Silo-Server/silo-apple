import Foundation
import XCTest
@testable import Silo

/// Folding one saved server's downloads into another entry of the same server.
final class DownloadStoreMergeTests: XCTestCase {
    /// Each side can hold the newer watch: whichever address the viewer last
    /// used away from home.
    func testAServerMergeKeepsTheNewerResumePointOfEachDownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func store(_ progress: [String: LocalProgressEntry], in directory: URL) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var file = DownloadStoreFile.empty
            file.localProgress = progress
            try JSONEncoder().encode(file)
                .write(to: directory.appendingPathComponent(DownloadFilePaths.storeFileName))
        }
        func watched(to position: Double, at time: TimeInterval, completed: Bool = false) -> LocalProgressEntry {
            LocalProgressEntry(position: position, duration: 1_500, completed: completed,
                               updatedAt: Date(timeIntervalSince1970: time))
        }
        let finishedAway = watched(to: 1_500, at: 200, completed: true)
        let continuedHere = watched(to: 900, at: 400)
        let onlyAway = watched(to: 60, at: 50)
        let source = root.appendingPathComponent("from/profile-1", isDirectory: true)
        let destination = root.appendingPathComponent("into", isDirectory: true)
        try store(["episode-1": finishedAway, "episode-2": watched(to: 300, at: 300), "episode-3": onlyAway], in: source)
        try store(["episode-1": watched(to: 120, at: 100), "episode-2": continuedHere],
                  in: destination.appendingPathComponent("profile-1", isDirectory: true))

        XCTAssertTrue(DownloadStore.mergeScopes([source], into: destination))

        let merged = try JSONDecoder().decode(DownloadStoreFile.self, from: Data(contentsOf: destination
            .appendingPathComponent("profile-1/\(DownloadFilePaths.storeFileName)")))
        XCTAssertEqual(merged.localProgress,
                       ["episode-1": finishedAway, "episode-2": continuedHere, "episode-3": onlyAway])
    }

    /// Both sides list a download the server knows. The one that finished it
    /// has the only copy of the file.
    func testAServerMergeKeepsTheSideThatFinishedADownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func record(_ status: LocalDownloadStatus, media: String?, revision: Int = 1, task: Int? = nil) -> DownloadRecord {
            DownloadRecord(id: "download-1", contentId: "movie-1", episodeId: nil, batchId: nil, mediaFileId: "42",
                format: "original", revision: revision, serverStatus: "ready", localStatus: status, fileSize: 4, bytesDownloaded: 0,
                mediaFilename: media, manifestFilename: nil, posterFilename: nil, backdropFilename: nil, logoFilename: nil,
                subtitleFilenames: [:], title: nil, subtitle: nil, type: "movie", seriesId: nil, seriesTitle: nil,
                seasonNumber: nil, episodeNumber: nil, posterThumbhash: nil, container: nil, stableIdentity: nil,
                registeredAt: Date(timeIntervalSince1970: 1), downloadedAt: nil, lastError: nil, retryCount: 0, taskIdentifier: task)
        }
        func write(_ record: DownloadRecord, file name: String?, in directory: URL) throws {
            let folder = directory.appendingPathComponent(DownloadFilePaths.directoryName(forDownloadId: record.id), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let name { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
            var file = DownloadStoreFile.empty
            file.records[record.id] = record
            try JSONEncoder().encode(file).write(to: directory.appendingPathComponent(DownloadFilePaths.storeFileName))
        }
        for finishedIsMoved in [true, false] {
            let source = root.appendingPathComponent("\(finishedIsMoved)/from/profile-1", isDirectory: true)
            let into = root.appendingPathComponent("\(finishedIsMoved)/into", isDirectory: true)
            let target = into.appendingPathComponent("profile-1", isDirectory: true)
            try write(record(.completed, media: "media.mp4"), file: "media.mp4", in: finishedIsMoved ? source : target)
            try write(record(.queued, media: nil), file: "manifest.json", in: finishedIsMoved ? target : source)

            XCTAssertTrue(DownloadStore.mergeScopes([source], into: into))

            let merged = try JSONDecoder().decode(DownloadStoreFile.self, from: Data(contentsOf:
                target.appendingPathComponent(DownloadFilePaths.storeFileName)))
            XCTAssertEqual(merged.records["download-1"]?.localStatus, .completed)
            let media = target.appendingPathComponent(DownloadFilePaths.directoryName(forDownloadId: "download-1"))
                .appendingPathComponent("media.mp4")
            XCTAssertEqual(try Data(contentsOf: media), Data("media.mp4".utf8))
        }

        // The other side's copy is worth less here: an older revision than
        // the finished file still waiting to be taken in, or no file at all.
        // And a transfer that runs needs its own record.
        let parked = DownloadFilePaths.finishedTransferFilename
        for (name, source, sourceFile, target, targetFile) in [
            ("newer", record(.completed, media: "media.mp4"), "media.mp4", record(.downloading, media: nil, revision: 2), parked),
            ("parked", record(.completed, media: "media.mp4"), "media.mp4", record(.downloading, media: nil), parked),
            ("missing", record(.completed, media: "media.mp4"), nil, record(.queued, media: nil), "manifest.json"),
            ("running", record(.completed, media: "media.mp4"), "media.mp4", record(.downloading, media: nil, task: 7), "manifest.json"),
        ] as [(String, DownloadRecord, String?, DownloadRecord, String)] {
            let from = root.appendingPathComponent("\(name)/from/profile-1", isDirectory: true)
            let into = root.appendingPathComponent("\(name)/into", isDirectory: true)
            let kept = into.appendingPathComponent("profile-1", isDirectory: true)
            try write(source, file: sourceFile, in: from)
            try write(target, file: targetFile, in: kept)

            XCTAssertTrue(DownloadStore.mergeScopes([from], into: into), name)

            let merged = try JSONDecoder().decode(DownloadStoreFile.self, from: Data(contentsOf:
                kept.appendingPathComponent(DownloadFilePaths.storeFileName)))
            XCTAssertEqual(merged.records["download-1"], target, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept
                .appendingPathComponent(DownloadFilePaths.directoryName(forDownloadId: "download-1"))
                .appendingPathComponent(targetFile).path), name)
        }
    }
}
