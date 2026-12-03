#if !os(tvOS)
import Foundation
import XCTest
@testable import Silo

/// Version row formatting/disambiguation and request-file resolution shared by
/// `DownloadOptionsSheet` and `SeriesDownloadSheet`.
final class SeriesDownloadVersionTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")

    private func version(
        fileId: Int,
        fileName: String? = nil,
        resolution: String? = "1080p",
        codecVideo: String? = "h264",
        codecAudio: String? = "aac",
        hdr: Bool? = false,
        container: String? = "mkv",
        fileSize: Int64? = 1_000_000_000,
        editionRaw: String? = nil,
        editionKey: String? = nil
    ) -> FileVersion {
        FileVersion(
            fileId: fileId,
            fileName: fileName,
            resolution: resolution,
            codecVideo: codecVideo,
            codecAudio: codecAudio,
            hdr: hdr,
            container: container,
            fileSize: fileSize,
            duration: nil,
            bitrate: nil,
            videoTracks: nil,
            audioTracks: nil,
            subtitleTracks: nil,
            chapters: nil,
            intro: nil,
            credits: nil,
            editionRaw: editionRaw,
            editionKey: editionKey
        )
    }

    func testRowsKeepDistinctSameResolutionVersionsIdentifiable() {
        let remux = version(fileId: 176, fileName: "S01E01.Remux.mkv", codecAudio: "flac", fileSize: 7_342_499_891)
        let encode = version(fileId: 113, fileName: "S01E01.Encode.mkv", codecAudio: "aac", fileSize: 984_332_049)

        let rows = DownloadVersionOptions.rows(from: [remux, encode], locale: locale)

        XCTAssertEqual(rows.count, 2)
        XCTAssertNotEqual(rows[0].title, rows[1].title)
        XCTAssertNotEqual(rows[0].detail, rows[1].detail)
        XCTAssertTrue(rows[0].detail?.contains("7.34") == true || rows[0].detail?.contains("7.3") == true)
        XCTAssertTrue(rows[1].detail?.contains("984") == true)
        XCTAssertFalse(rows[0].detail?.contains("H.264") == true)
    }

    func testBatchRowsOmitSingleEpisodeFileSizesWhileKeepingDisambiguation() {
        let remux = version(fileId: 176, fileName: "S01E01.Remux.mkv", codecAudio: "flac", fileSize: 7_342_499_891)
        let encode = version(fileId: 113, fileName: "S01E01.Encode.mkv", codecAudio: "aac", fileSize: 984_332_049)

        let distinctRows = DownloadVersionOptions.rows(from: [remux, encode], includeSize: false, locale: locale)

        XCTAssertEqual(distinctRows.count, 2)
        XCTAssertEqual(distinctRows[0].detail, "MKV")
        XCTAssertEqual(distinctRows[1].detail, "MKV")

        // When two versions share the same title and container, omitting sizes in
        // batch mode still disambiguates both the explicit rows and the Auto summary.
        let sameTitleRemux = version(fileId: 176, fileName: "S01E01.Remux.mkv", codecAudio: "aac", fileSize: 7_342_499_891)
        let sameTitleEncode = version(fileId: 113, fileName: "S01E01.Encode.mkv", codecAudio: "aac", fileSize: 984_332_049)

        let collidingRows = DownloadVersionOptions.rows(
            from: [sameTitleRemux, sameTitleEncode],
            includeSize: false,
            locale: locale
        )
        XCTAssertEqual(collidingRows.count, 2)
        XCTAssertNotEqual(collidingRows[0].detail, collidingRows[1].detail)
        XCTAssertTrue(collidingRows[0].detail?.contains("S01E01.Remux.mkv") == true)
        XCTAssertTrue(collidingRows[1].detail?.contains("S01E01.Encode.mkv") == true)
        XCTAssertFalse(collidingRows[0].detail?.contains("GB") == true)

        let autoDetail = DownloadVersionOptions.autoDetail(
            for: sameTitleRemux,
            in: [sameTitleRemux, sameTitleEncode],
            includeSize: false,
            locale: locale
        )
        XCTAssertTrue(autoDetail.contains("S01E01.Remux.mkv"))
        XCTAssertFalse(autoDetail.contains("GB"))
    }

    func testZeroFileSizeIsOmittedFromRowDetailAndAutoDetail() {
        let unprobed = version(fileId: 301, codecAudio: "flac", fileSize: 0)
        let known = version(fileId: 302, codecAudio: "aac", fileSize: 984_332_049)

        let rows = DownloadVersionOptions.rows(from: [unprobed, known], locale: locale)
        XCTAssertEqual(rows[0].detail, "MKV")

        let autoDetail = DownloadVersionOptions.autoDetail(
            for: unprobed,
            in: [unprobed, known],
            includeSize: true,
            locale: locale
        )
        XCTAssertEqual(autoDetail, DetailPlaybackFormatting.versionPrimaryText(unprobed))
    }

    func testRowsAndAutoDetailHonorExplicitLocale() {
        let frLocale = Locale(identifier: "fr_FR")
        let remux = version(fileId: 176, codecAudio: "flac", fileSize: 7_342_499_891)
        let encode = version(fileId: 113, codecAudio: "aac", fileSize: 984_332_049)
        let expectedSize = LocaleFormat.bytes(7_342_499_891, locale: frLocale)

        let rows = DownloadVersionOptions.rows(from: [remux, encode], locale: frLocale)
        let autoDetail = DownloadVersionOptions.autoDetail(for: remux, in: [remux, encode], locale: frLocale)

        XCTAssertEqual(rows[0].detail, "MKV · \(expectedSize)")
        XCTAssertTrue(autoDetail.contains(expectedSize))
    }

    func testRowsDisambiguateIdenticalFilesInsideSameNamedEdition() {
        let first = version(
            fileId: 10,
            fileName: "/media/Show/S01E01.GroupA.mkv",
            fileSize: 2_000_000_000,
            editionRaw: "Director's Cut",
            editionKey: "directors-cut"
        )
        let second = version(
            fileId: 11,
            fileName: "/media/Show/S01E01.GroupB.mkv",
            fileSize: 2_000_000_000,
            editionRaw: "Director's Cut",
            editionKey: "directors-cut"
        )

        let rows = DownloadVersionOptions.rows(from: [first, second], locale: locale)

        XCTAssertEqual(rows.count, 2)
        XCTAssertNotEqual(rows[0].detail, rows[1].detail)
        XCTAssertTrue(rows[0].detail?.contains("S01E01.GroupA.mkv") == true)
        XCTAssertTrue(rows[1].detail?.contains("S01E01.GroupB.mkv") == true)
        XCTAssertFalse(rows[0].detail?.contains("Director's Cut") == true)
    }

    func testRowsFallBackToFileIdWhenFilenameAlsoCollides() {
        let first = version(fileId: 21, fileName: "same.mkv", fileSize: 1_500_000_000)
        let second = version(fileId: 22, fileName: "same.mkv", fileSize: 1_500_000_000)

        let rows = DownloadVersionOptions.rows(from: [first, second], locale: locale)

        XCTAssertNotEqual(rows[0].detail, rows[1].detail)
        XCTAssertTrue(rows[0].detail?.contains("21") == true)
        XCTAssertTrue(rows[1].detail?.contains("22") == true)
    }

    func testAutoDetailIncludesSizeForSingleEpisodeAndOmitsSizeForBatch() {
        let remux = version(fileId: 176, codecAudio: "flac", fileSize: 7_342_499_891)
        let encode = version(fileId: 113, codecAudio: "aac", fileSize: 984_332_049)

        let episodeDetail = DownloadVersionOptions.autoDetail(
            for: remux,
            in: [remux, encode],
            includeSize: true,
            locale: locale
        )
        let batchDetail = DownloadVersionOptions.autoDetail(
            for: remux,
            in: [remux, encode],
            includeSize: false,
            locale: locale
        )

        XCTAssertTrue(episodeDetail.contains("GB"))
        XCTAssertFalse(batchDetail.contains("GB"))
        XCTAssertTrue(batchDetail.contains("1080p"))
    }

    func testRequestFileIdResolvesAutoExplicitPinAndEditionSwitch() {
        let standard4k = version(
            fileId: 201, resolution: "2160p", codecVideo: "hevc", hdr: true, fileSize: 5_600_000_000
        )
        let standard1080 = version(
            fileId: 202, resolution: "1080p", codecVideo: "h264", hdr: false, fileSize: 2_400_000_000
        )
        let extended1080 = version(
            fileId: 203, resolution: "1080p", codecVideo: "hevc", hdr: false, fileSize: 3_100_000_000,
            editionRaw: "Extended", editionKey: "extended"
        )
        let all = [standard4k, standard1080, extended1080]

        // Auto resolves to the best standard-edition file.
        let autoPick = DownloadRequestOptions.fileId(
            versions: all,
            selectedFileId: nil,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: nil
        )
        XCTAssertEqual(autoPick, 201)

        // Pinning the smaller 1080p file sends that exact file ID.
        let pinned = DownloadRequestOptions.fileId(
            versions: all,
            selectedFileId: 202,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: nil
        )
        XCTAssertEqual(pinned, 202)

        // Switching to Extended edition with Auto (selectedFileId: nil) picks Extended's file.
        let switchedEdition = DownloadRequestOptions.fileId(
            versions: all,
            selectedFileId: nil,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: "extended"
        )
        XCTAssertEqual(switchedEdition, 203)
    }
}
#endif
