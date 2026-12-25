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
}
