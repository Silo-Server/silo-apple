#if !os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// What the app expects a download to take before the server has prepared it.
final class DownloadSizeEstimateTests: XCTestCase {
    private let options = [
        DownloadQualityOption(preset: "original", bitrateKbps: nil, maxHeight: nil),
        DownloadQualityOption(preset: "20mbps", bitrateKbps: 20_000, maxHeight: 2160),
        DownloadQualityOption(preset: "1mbps", bitrateKbps: 1_000, maxHeight: 480),
    ]

    private func film(bytes: Int64, seconds: Double?, audioTracks: Int = 1) throws -> FileVersion {
        let track = #"{"index":1,"codec":"dts","channels":6,"language":"eng","default":true}"#
        let tracks = Array(repeating: track, count: audioTracks).joined(separator: ",")
        let duration = seconds.map { #""duration":\#($0),"# } ?? ""
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(FileVersion.self, from: Data(
            #"{"file_id":1,\#(duration)"file_size":\#(bytes),"audio_tracks":[\#(tracks)]}"#.utf8))
    }

    /// Measured: the server prepared this 49.66 GB, 73 minute original with
    /// two audio tracks at 1 Mbps as a file of 395,885,365 bytes.
    func testAPreparedQualityIsJudgedByItsOwnSizeNotTheOriginals() throws {
        let versions = [try film(bytes: 49_664_186_936, seconds: 4_399, audioTracks: 2)]
        let free: Int64 = 43_000_000_000

        let original = DownloadSizeEstimate.estimate(versions: versions, fileId: 1, quality: "original", options: options)
        XCTAssertEqual(original?.maxBytes, 49_664_186_936)
        XCTAssertNotNil(original?.warningMessage(availableBytes: free))

        let prepared = try XCTUnwrap(
            DownloadSizeEstimate.estimate(versions: versions, fileId: 1, quality: "1mbps", options: options))
        XCTAssertGreaterThan(prepared.maxBytes, 395_885_365)
        XCTAssertNil(prepared.warningMessage(availableBytes: free))
        // Little room left: it may not fit.
        XCTAssertNotNil(prepared.warningMessage(availableBytes: 300_000_000))
    }

    func testAPreparedQualityNeverExpectsMoreThanTheOriginal() throws {
        let versions = [try film(bytes: 4_000_000_000, seconds: 7_200)]
        XCTAssertEqual(
            DownloadSizeEstimate.estimate(versions: versions, fileId: 1, quality: "20mbps", options: options)?.maxBytes,
            4_000_000_000)
    }

    func testNothingIsClaimedWithoutABitrateOrALength() throws {
        let known = [try film(bytes: 49_000_000_000, seconds: 7_200)]
        XCTAssertNil(DownloadSizeEstimate.estimate(versions: known, fileId: 1, quality: "5mbps", options: options))
        let unknown = [try film(bytes: 49_000_000_000, seconds: nil)]
        XCTAssertNil(DownloadSizeEstimate.estimate(versions: unknown, fileId: 1, quality: "1mbps", options: options))
    }
}
#endif
