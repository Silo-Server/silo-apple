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

    func testAutoDetailIncludesContainerWhenContainerAloneDistinguishesVersions() {
        let mkv = version(
            fileId: 401,
            fileName: "S01E01.mkv",
            codecAudio: "aac",
            container: "mkv",
            fileSize: 1_500_000_000
        )
        let mp4 = version(
            fileId: 402,
            fileName: "S01E01.mp4",
            codecAudio: "aac",
            container: "mp4",
            fileSize: 1_500_000_000
        )

        // Single-episode mode with equal sizes: container is the only difference.
        let equalSizeMkv = DownloadVersionOptions.autoDetail(
            for: mkv,
            in: [mkv, mp4],
            includeSize: true,
            locale: locale
        )
        let equalSizeMp4 = DownloadVersionOptions.autoDetail(
            for: mp4,
            in: [mkv, mp4],
            includeSize: true,
            locale: locale
        )
        XCTAssertNotEqual(equalSizeMkv, equalSizeMp4)
        XCTAssertTrue(equalSizeMkv.contains("MKV"))
        XCTAssertTrue(equalSizeMp4.contains("MP4"))

        // Batch mode (sizes omitted) even when raw sizes differ: container is still the only difference.
        let biggerMkv = version(
            fileId: 403,
            fileName: "S01E01.mkv",
            codecAudio: "aac",
            container: "mkv",
            fileSize: 6_000_000_000
        )
        let batchMkv = DownloadVersionOptions.autoDetail(
            for: biggerMkv,
            in: [biggerMkv, mp4],
            includeSize: false,
            locale: locale
        )
        let batchMp4 = DownloadVersionOptions.autoDetail(
            for: mp4,
            in: [biggerMkv, mp4],
            includeSize: false,
            locale: locale
        )
        XCTAssertNotEqual(batchMkv, batchMp4)
        XCTAssertTrue(batchMkv.contains("MKV"))
        XCTAssertTrue(batchMp4.contains("MP4"))

        // Single-episode mode when sizes already distinguish the two versions: keep Auto concise.
        let distinctSizeMkv = DownloadVersionOptions.autoDetail(
            for: biggerMkv,
            in: [biggerMkv, mp4],
            includeSize: true,
            locale: locale
        )
        XCTAssertFalse(distinctSizeMkv.contains("MKV"))
        XCTAssertTrue(distinctSizeMkv.contains("GB"))
    }

    func testSeriesSheetRequestFileIdAndEditionSeeding() {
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

        // Opening edition seeds to the cut containing the initial pick.
        let seededStandard = SeriesDownloadSheet.openingEditionId(
            currentEditionId: nil,
            versions: all,
            selectedFileId: nil,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            lastEditionKey: nil,
            variants: nil
        )
        let seededExtended = SeriesDownloadSheet.openingEditionId(
            currentEditionId: nil,
            versions: all,
            selectedFileId: 203,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            lastEditionKey: nil,
            variants: nil
        )
        XCTAssertEqual(seededStandard, "")
        XCTAssertEqual(seededExtended, "extended")

        // Auto resolves within the seeded edition; explicit pin wins; edition switch picks that edition.
        let autoPick = SeriesDownloadSheet.resolvedRequestFileId(
            versions: all,
            selectedFileId: nil,
            fallbackEpisodeFileId: 999,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: seededStandard,
            lastEditionKey: nil,
            variants: nil
        )
        XCTAssertEqual(autoPick, 201)

        let pinned = SeriesDownloadSheet.resolvedRequestFileId(
            versions: all,
            selectedFileId: 202,
            fallbackEpisodeFileId: 999,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: seededStandard,
            lastEditionKey: nil,
            variants: nil
        )
        XCTAssertEqual(pinned, 202)

        let switchedEdition = SeriesDownloadSheet.resolvedRequestFileId(
            versions: all,
            selectedFileId: nil,
            fallbackEpisodeFileId: 999,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: "extended",
            lastEditionKey: nil,
            variants: nil
        )
        XCTAssertEqual(switchedEdition, 203)

        // When versions haven't loaded yet, fall back to a pre-loaded pin or episodeFileId.
        let emptyFallback = SeriesDownloadSheet.resolvedRequestFileId(
            versions: [],
            selectedFileId: nil,
            fallbackEpisodeFileId: 202,
            lastFileId: nil,
            lastFileInProgress: false,
            preferredQualityId: nil,
            editionId: nil,
            lastEditionKey: nil,
            variants: nil
        )
        XCTAssertEqual(emptyFallback, 202)

        // Removing a previously pinned file ID sanitizes it back to nil (Auto) once versions are loaded.
        XCTAssertEqual(SeriesDownloadSheet.sanitizedFileId(999, in: []), 999)
        XCTAssertNil(SeriesDownloadSheet.sanitizedFileId(999, in: all))
        XCTAssertEqual(SeriesDownloadSheet.sanitizedFileId(202, in: all), 202)
    }

    func testValidatedEpisodeFileIdPreservesEpisodeFilePinBeforeWatchDetailLoads() {
        let epFiles = [
            EpisodeFile(fileId: 176, resolution: "1080p", codecVideo: "h264", hdr: false, audioChannels: 6, container: "mkv", fileSize: 7_342_499_891),
            EpisodeFile(fileId: 113, resolution: "1080p", codecVideo: "h264", hdr: false, audioChannels: 2, container: "mkv", fileSize: 984_332_049),
        ]

        // Before watch detail arrives, a pin belonging to episode.files is preserved.
        XCTAssertEqual(
            DownloadVersionOptions.validatedEpisodeFileId(113, watchDetailVersions: nil, episodeFiles: epFiles),
            113
        )
        // A stale pin from another episode is still rejected.
        XCTAssertNil(
            DownloadVersionOptions.validatedEpisodeFileId(999, watchDetailVersions: nil, episodeFiles: epFiles)
        )
        // Once watch detail arrives, validation uses its versions list.
        let loaded = [version(fileId: 176)]
        XCTAssertNil(
            DownloadVersionOptions.validatedEpisodeFileId(113, watchDetailVersions: loaded, episodeFiles: epFiles)
        )
        XCTAssertEqual(
            DownloadVersionOptions.validatedEpisodeFileId(176, watchDetailVersions: loaded, episodeFiles: epFiles),
            176
        )
    }

    func testEpisodeVersionLoadFenceRejectsOwnerScopeGenerationAndInvalidationChanges() {
        let ownerA = SessionOwner(serverID: "srv-1", accountID: "acct-1", profileID: "prof-a")
        let ownerB = SessionOwner(serverID: "srv-1", accountID: "acct-1", profileID: "prof-b")
        let fence = SeriesDownloadSheet.EpisodeVersionLoadFence(
            generation: 2,
            episodeId: "ep-1",
            libraryId: 10,
            owner: ownerA,
            writeToken: 5
        )

        XCTAssertTrue(fence.matches(generation: 2, episodeId: "ep-1", libraryId: 10, owner: ownerA, wasInvalidated: false))
        XCTAssertFalse(fence.matches(generation: 3, episodeId: "ep-1", libraryId: 10, owner: ownerA, wasInvalidated: false))
        XCTAssertFalse(fence.matches(generation: 2, episodeId: "ep-2", libraryId: 10, owner: ownerA, wasInvalidated: false))
        XCTAssertFalse(fence.matches(generation: 2, episodeId: "ep-1", libraryId: 11, owner: ownerA, wasInvalidated: false))
        XCTAssertFalse(fence.matches(generation: 2, episodeId: "ep-1", libraryId: 10, owner: ownerB, wasInvalidated: false))
        XCTAssertFalse(fence.matches(generation: 2, episodeId: "ep-1", libraryId: 10, owner: ownerA, wasInvalidated: true))
    }
}
#endif
