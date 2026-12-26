import Foundation
#if os(iOS)
import XCTest
import UIKit
@testable import Silo

final class MetadataCurationTests: XCTestCase {

    // MARK: - Permissions Policy

    func testPermissionsMirrorServerActingAdminRules() {
        let admin = makeAccount(id: "1", username: "admin", role: .admin, permissions: nil)
        let adminWithExplicit = makeAccount(
            id: "1",
            username: "admin",
            role: .admin,
            permissions: ["metadata_curation"]
        )
        let curator = makeAccount(
            id: "2",
            username: "curator",
            role: .user,
            permissions: ["metadata_curation"]
        )
        let viewer = makeAccount(id: "3", username: "viewer", role: .user, permissions: [])

        let primaryProfile = makeProfile(id: "p1", isPrimary: true, isChild: false)
        let kidProfile = makeProfile(id: "p2", isPrimary: false, isChild: true)

        // Admin on primary profile or before profile selection has full powers.
        XCTAssertTrue(MetadataCurationPolicy.isActingAdmin(account: admin, profile: primaryProfile))
        XCTAssertTrue(MetadataCurationPolicy.canCurateMetadata(account: admin, profile: primaryProfile))
        XCTAssertTrue(MetadataCurationPolicy.canEditArtwork(account: admin, profile: primaryProfile))
        XCTAssertTrue(MetadataCurationPolicy.isActingAdmin(account: admin, profile: nil))
        XCTAssertTrue(MetadataCurationPolicy.canEditArtwork(account: admin, profile: nil))

        // Admin on a non-primary/kid profile drops implicit admin bypass.
        XCTAssertFalse(MetadataCurationPolicy.isActingAdmin(account: admin, profile: kidProfile))
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: admin, profile: kidProfile))
        XCTAssertFalse(MetadataCurationPolicy.canCurateMetadata(account: admin, profile: kidProfile))

        // Explicit permissions still hold on non-primary profiles, while artwork stays admin-only.
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: adminWithExplicit, profile: kidProfile))
        XCTAssertTrue(MetadataCurationPolicy.canCurateMetadata(account: adminWithExplicit, profile: kidProfile))

        // Delegated non-admin curator can edit/match/refresh metadata, never artwork.
        XCTAssertFalse(MetadataCurationPolicy.isActingAdmin(account: curator, profile: primaryProfile))
        XCTAssertTrue(MetadataCurationPolicy.canCurateMetadata(account: curator, profile: primaryProfile))
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: curator, profile: primaryProfile))

        // Regular viewer or signed-out state gets nothing.
        XCTAssertFalse(MetadataCurationPolicy.canCurateMetadata(account: viewer, profile: primaryProfile))
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: viewer, profile: primaryProfile))
        XCTAssertFalse(MetadataCurationPolicy.canCurateMetadata(account: nil, profile: primaryProfile))

        // Fail closed when a profile ID is selected but the profile record has not loaded yet or mismatches.
        XCTAssertFalse(MetadataCurationPolicy.isActingAdmin(account: admin, profile: nil, activeProfileId: "p2"))
        XCTAssertFalse(MetadataCurationPolicy.canCurateMetadata(account: admin, profile: nil, activeProfileId: "p2"))
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: admin, profile: nil, activeProfileId: "p2"))
        XCTAssertFalse(MetadataCurationPolicy.isActingAdmin(account: admin, profile: primaryProfile, activeProfileId: "p2"))
        XCTAssertTrue(MetadataCurationPolicy.isActingAdmin(account: admin, profile: primaryProfile, activeProfileId: "p1"))
        XCTAssertTrue(MetadataCurationPolicy.canCurateMetadata(account: adminWithExplicit, profile: nil, activeProfileId: "p2"))
        XCTAssertFalse(MetadataCurationPolicy.canEditArtwork(account: adminWithExplicit, profile: nil, activeProfileId: "p2"))
    }

    // MARK: - Diff-Only Nullable Metadata Patch Encoding

    func testMetadataPatchOmitsUnchangedAndEncodesExplicitNullOnClear() throws {
        var patch = AdminItemMetadataPatch()
        XCTAssertTrue(patch.isEmpty)

        patch.title = "Dune: Part Two"
        patch.releaseDate = .clear
        patch.ratingImdb = .set(8.6)
        patch.ratingTmdb = .clear
        patch.lockedFields = [0, 6, 13]
        XCTAssertFalse(patch.isEmpty)

        let data = try JSONEncoder().encode(patch)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["title"] as? String, "Dune: Part Two")
        XCTAssertTrue(json.keys.contains("release_date"))
        XCTAssertTrue(json["release_date"] is NSNull)
        XCTAssertEqual(json["rating_imdb"] as? Double, 8.6)
        XCTAssertTrue(json.keys.contains("rating_tmdb"))
        XCTAssertTrue(json["rating_tmdb"] is NSNull)
        XCTAssertEqual(json["locked_fields"] as? [Int], [0, 6, 13])
        XCTAssertNil(json["lock_fields"])

        var locks = AdminItemMetadataPatch()
        locks.lockFields = [14]
        locks.unlockFields = [0]
        XCTAssertFalse(locks.isEmpty)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(locks)) as? [String: [Int]],
                       ["lock_fields": [14], "unlock_fields": [0]])
        for (json, supported) in [(#"{"lock_changes":true}"#, true), ("{}", nil)] as [(String, Bool?)] {
            let capabilities = try HTTPClient.makeJSONDecoder().decode(MetadataCatalogCapabilities.self, from: Data(json.utf8))
            XCTAssertEqual(capabilities.lockChanges, supported)
        }

        // Untouched fields must be absent so PATCH stays diff-only.
        XCTAssertFalse(json.keys.contains("overview"))
        XCTAssertFalse(json.keys.contains("first_air_date"))
        XCTAssertFalse(json.keys.contains("air_time"))
        XCTAssertFalse(json.keys.contains("genres"))
    }

    // MARK: - Field Lock Mapping

    func testFieldLockMappingMatchesServerContract() {
        XCTAssertEqual(
            MetadataFieldLock.supportedLocks(for: "movie"),
            [.name, .overview, .contentRating, .runtime, .releaseDates, .rating, .genres, .studios, .tags, .images, .poster, .backdrop, .logo]
        )
        XCTAssertEqual(
            MetadataFieldLock.supportedLocks(for: "series"),
            [.name, .overview, .contentRating, .releaseDates, .airSchedule, .rating, .genres, .studios, .tags, .images, .poster, .backdrop, .logo]
        )
        XCTAssertEqual(MetadataFieldLock.supportedLocks(for: "season"), [.name, .overview, .releaseDates, .poster, .backdrop])
        XCTAssertEqual(MetadataFieldLock.supportedLocks(for: "episode"), [.name, .overview, .runtime, .releaseDates, .still])

        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "sort_title", mediaType: "movie"), .name)
        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "tagline", mediaType: "movie"), .overview)
        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "air_timezone", mediaType: "series"), .airSchedule)
        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "countries", mediaType: "movie"), .tags)
        XCTAssertNil(MetadataFieldLock.lock(forFieldKey: "runtime", mediaType: "season"))
        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "runtime", mediaType: "episode"), .runtime)
    }

    // MARK: - Smart Query Detection

    func testDetectedMatchQueryParsesIdsAndProviderURLs() {
        XCTAssertEqual(
            DetectedMatchQuery.parse("Dune: Part Two"),
            DetectedMatchQuery(title: "Dune: Part Two")
        )
        XCTAssertEqual(
            DetectedMatchQuery.parse("TT15239678"),
            DetectedMatchQuery(imdbId: "tt15239678")
        )
        XCTAssertEqual(
            DetectedMatchQuery.parse("https://www.imdb.com/title/tt15239678/?ref_=nv_sr_srsg_0"),
            DetectedMatchQuery(imdbId: "tt15239678")
        )
        XCTAssertEqual(
            DetectedMatchQuery.parse("https://www.themoviedb.org/movie/693134-dune-part-two"),
            DetectedMatchQuery(tmdbId: "693134")
        )
        XCTAssertEqual(
            DetectedMatchQuery.parse("https://www.themoviedb.org/tv/95396-severance"),
            DetectedMatchQuery(tmdbId: "95396")
        )
        XCTAssertEqual(
            DetectedMatchQuery.parse("https://thetvdb.com/dereferrer/series/371980"),
            DetectedMatchQuery(tvdbId: "371980")
        )
    }

    // MARK: - Artwork Slots & Upload Validation

    func testArtworkSlotsExcludeLogosForSeasons() {
        XCTAssertEqual(MetadataImageSlot.slots(forMediaType: "movie"), [.poster, .backdrop, .logo])
        XCTAssertEqual(MetadataImageSlot.slots(forMediaType: "series"), [.poster, .backdrop, .logo])
        XCTAssertEqual(MetadataImageSlot.slots(forMediaType: "season"), [.poster, .backdrop])
        XCTAssertEqual(MetadataImageSlot.slots(forMediaType: "episode"), [.still])
    }

    func testImageUploadValidatorChecksFormatsAndSizeCap() throws {
        XCTAssertThrowsError(try ImageUploadValidator.validate(Data())) { error in
            XCTAssertEqual(error as? ImageUploadValidationError, .empty)
        }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        let validatedJpeg = try ImageUploadValidator.validate(jpeg)
        XCTAssertEqual(validatedJpeg.mimeType, "image/jpeg")
        XCTAssertEqual(validatedJpeg.fileExtension, "jpg")

        let png = try XCTUnwrap(image.pngData())
        XCTAssertThrowsError(try ImageUploadValidator.validate(Data(png.prefix(8))))
        let validatedPng = try ImageUploadValidator.validate(png)
        XCTAssertEqual(validatedPng.mimeType, "image/png")
        XCTAssertEqual(validatedPng.fileExtension, "png")

        let webp = try XCTUnwrap(Data(base64Encoded: "UklGRiQAAABXRUJQVlA4IBgAAAAwAQCdASoCAAIAAUAmJaQAA3AA/v02aAA="))
        let validatedWebp = try ImageUploadValidator.validate(webp)
        XCTAssertEqual(validatedWebp.mimeType, "image/webp")
        XCTAssertEqual(validatedWebp.fileExtension, "webp")

        let bogus = Data("not-an-image".utf8)
        XCTAssertThrowsError(try ImageUploadValidator.validate(bogus)) { error in
            XCTAssertEqual(error as? ImageUploadValidationError, .unsupportedFormat)
        }

        var oversized = Data(repeating: 0, count: ImageUploadValidator.maxBytes + 1)
        oversized[0] = 0xFF
        oversized[1] = 0xD8
        oversized[2] = 0xFF
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try oversized.write(to: url)
        XCTAssertThrowsError(try ImageUploadValidator.read(url)) { error in
            XCTAssertEqual(error as? ImageUploadValidationError, .tooLarge(maxBytes: ImageUploadValidator.maxBytes))
        }
        XCTAssertThrowsError(try ImageUploadValidator.validate(oversized)) { error in
            XCTAssertEqual(error as? ImageUploadValidationError, .tooLarge(maxBytes: ImageUploadValidator.maxBytes))
        }
    }

    func testMultipartArtworkUploadBodyFormat() throws {
        let png = ValidatedUploadImage(
            data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            mimeType: "image/png",
            fileExtension: "png"
        )
        let body = APIv2Client.artworkUploadMultipartBody(slot: "poster", image: png, boundary: "BOUNDARY123")
        let utf8Prefix = String(decoding: body, as: UTF8.self)

        XCTAssertTrue(utf8Prefix.contains("--BOUNDARY123\r\nContent-Disposition: form-data; name=\"type\"\r\n\r\nposter\r\n"))
        XCTAssertTrue(utf8Prefix.contains("Content-Disposition: form-data; name=\"image\"; filename=\"artwork.png\"\r\n"))
        XCTAssertTrue(utf8Prefix.contains("Content-Type: image/png\r\n\r\n"))
        XCTAssertTrue(utf8Prefix.hasSuffix("\r\n--BOUNDARY123--\r\n"))
    }

    // MARK: - Retry Safety & Card Targets

    func testAdminCurationMutationsAreRegisteredNonRetryable() {
        let paths: [(String, String)] = [
            ("POST", "/api/v2/admin/items/movie:42/match/search"),
            ("POST", "/api/v2/admin/items/movie:42/match/apply"),
            ("POST", "/api/v2/admin/items/movie:42/images/apply"),
            ("POST", "/api/v2/admin/items/movie:42/images/upload"),
            ("PATCH", "/api/v2/admin/items/movie:42/metadata"),
            ("POST", "/api/v2/admin/items/movie:42/refresh-metadata"),
            ("POST", "/api/v2/admin/items/movie:42/metadata-translation"),
        ]
        for (method, path) in paths {
            XCTAssertEqual(
                APIv2MutationCatalog.operation(method: method, path: path)?.retrySafety,
                .nonRetryable,
                "\(method) \(path) must be classified non-retryable"
            )
        }
    }

    func testCardCurationTargetFiltersToMoviesAndSeries() {
        XCTAssertNotNil(MetadataCurationTarget.fromCard(
            contentId: "movie:10",
            mediaType: "movie",
            title: "Dune",
            year: 2021,
            libraryId: 1,
            posterUrl: nil
        ))
        XCTAssertNotNil(MetadataCurationTarget.fromCard(
            contentId: "series:20",
            mediaType: "series",
            title: "Severance",
            year: 2022,
            libraryId: 2,
            posterUrl: nil
        ))
        XCTAssertNil(MetadataCurationTarget.fromCard(
            contentId: "episode:30",
            mediaType: "episode",
            title: "Pilot",
            year: nil,
            libraryId: 2,
            posterUrl: nil
        ))
        XCTAssertNil(MetadataCurationTarget.fromCard(
            contentId: "person:40",
            mediaType: "person",
            title: "Denis Villeneuve",
            year: nil,
            libraryId: nil,
            posterUrl: nil
        ))
    }

    func testAdminTaskJobDecodesV2StateAndFailure() throws {
        let succeededJSON = Data("""
        {
          "id": "job_123",
          "kind": "refresh_item_metadata",
          "state": "succeeded",
          "terminal": true,
          "item_result": {
            "requested_content_id": "movie:10",
            "refresh_content_id": "movie:10",
            "detail_content_id": "movie:99",
            "matched_files": 1,
            "new_files": 0,
            "artwork_cache_incomplete": false
          }
        }
        """.utf8)
        let decoder = HTTPClient.makeJSONDecoder()
        let succeeded = try decoder.decode(AdminTaskJob.self, from: succeededJSON)
        XCTAssertTrue(succeeded.isTerminal)
        XCTAssertTrue(succeeded.isSuccess)
        XCTAssertEqual(succeeded.itemResult?.detailContentId, "movie:99")

        let failedJSON = Data("""
        {
          "id": "job_456",
          "kind": "refresh_item_metadata",
          "state": "failed",
          "terminal": true,
          "failure": {
            "type": "https://silo.example/problems/provider_failed",
            "title": "Provider unavailable",
            "detail": "TMDB timed out",
            "retryable": true
          }
        }
        """.utf8)
        let failed = try decoder.decode(AdminTaskJob.self, from: failedJSON)
        XCTAssertTrue(failed.isTerminal)
        XCTAssertFalse(failed.isSuccess)
        XCTAssertEqual(failed.failure?.displayMessage, "TMDB timed out")
    }

    // MARK: - Edit Metadata Locks, Precision & Validation

    @MainActor
    func testEditMetadataPreservesUnknownLocksAndLosslessRatings() throws {
        let detailJSON = Data("""
        {
          "content_id": "movie:10",
          "type": "movie",
          "title": "Dune",
          "year": 2021,
          "runtime": 155,
          "rating_imdb": 8.24,
          "rating_tmdb": 8.175,
          "locked_fields": [4, 5, 12]
        }
        """.utf8)
        let detail = try HTTPClient.makeJSONDecoder().decode(ItemDetail.self, from: detailJSON)
        let target = MetadataCurationTarget.from(detail: detail, libraryId: 1)
        let vm = EditMetadataViewModel(target: target, preloadedDetail: detail)

        // Opening the sheet must not dirty high-precision ratings or drop unknown server locks.
        XCTAssertEqual(vm.ratingImdb, "8.24")
        XCTAssertEqual(vm.ratingTmdb, "8.175")
        XCTAssertFalse(vm.hasUnsavedChanges)
        XCTAssertTrue(vm.buildPatch().isEmpty)

        // Editing title auto-locks .name (0) while preserving cast (4), crew (5), and videos (12).
        vm.title = "Dune: Part One"
        XCTAssertTrue(vm.hasUnsavedChanges)
        let titlePatch = vm.buildPatch()
        XCTAssertEqual(titlePatch.title, "Dune: Part One")
        XCTAssertEqual(titlePatch.ratingImdb, .unchanged)
        XCTAssertEqual(titlePatch.ratingTmdb, .unchanged)
        XCTAssertEqual(titlePatch.lockedFields, [0, 4, 5, 12])

        // Deliberate small precision rating edits are preserved (no rounding tolerance drop).
        vm.ratingImdb = "8.24001"
        XCTAssertEqual(vm.buildPatch().ratingImdb, .set(8.24001))
        vm.ratingImdb = "8.24"

        // Clearing year/runtime encodes 0 (matching server non-nullable int semantics),
        // while clearable ratings encode explicit JSON null.
        vm.yearText = ""
        vm.runtimeText = ""
        vm.ratingImdb = ""
        let clearPatch = vm.buildPatch()
        let encoded = try JSONEncoder().encode(clearPatch)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["year"] as? Int, 0)
        XCTAssertEqual(json["runtime"] as? Int, 0)
        XCTAssertTrue(json.keys.contains("rating_imdb"))
        XCTAssertTrue(json["rating_imdb"] is NSNull)

        // Non-numeric input surfaces a validation error instead of silently dropping the edit.
        vm.runtimeText = "abc"
        XCTAssertNotNil(vm.validationError)

        // Non-clearable structural numbers (season_number / episode_number) reject blank clears.
        let episodeJSON = Data("""
        {
          "content_id": "episode:42",
          "type": "episode",
          "title": "Pilot",
          "season_number": 1,
          "episode_number": 1
        }
        """.utf8)
        let episodeDetail = try HTTPClient.makeJSONDecoder().decode(ItemDetail.self, from: episodeJSON)
        let epVM = EditMetadataViewModel(
            target: MetadataCurationTarget.from(detail: episodeDetail, libraryId: 1),
            preloadedDetail: episodeDetail
        )
        epVM.episodeNumberText = ""
        XCTAssertNotNil(epVM.validationError)
        XCTAssertNil(epVM.buildPatch().episodeNumber)
    }

    // MARK: - Fix Match Scope Isolation & Target Allow-Lists

    @MainActor
    func testTranslationAndConcurrentUnlockPreserveLocalIntent() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let initial = try decoder.decode(ItemDetail.self, from: Data(#"{"content_id":"item","type":"movie","title":"A","locked_fields":[0,92]}"#.utf8))
        let fresh = try decoder.decode(ItemDetail.self, from: Data(#"{"content_id":"item","type":"movie","title":"B","overview":"Translated","locked_fields":[0,92]}"#.utf8))
        let model = EditMetadataViewModel(target: .from(detail: initial), preloadedDetail: initial)
        model.acceptSnapshot(fresh)
        XCTAssertEqual(model.overview, "Translated")
        XCTAssertFalse(model.hasUnsavedChanges)
        model.title = "My edit"
        model.acceptSnapshot(initial)
        XCTAssertEqual(model.title, "My edit")
        XCTAssertNotNil(model.errorMessage)
        let locks = try XCTUnwrap(model.buildPatch().lockedFields)
        XCTAssertEqual(model.reconciledLocks(locks, latest: [15]), [0, 15])
        XCTAssertEqual(model.lockChanges(locks).lock, [0])
        XCTAssertEqual(model.lockChanges(locks).unlock, [])
        model.toggleLock(.name)
        XCTAssertEqual(model.reconciledLocks(try XCTUnwrap(model.buildPatch().lockedFields), latest: [0, 15]), [15])
    }

    @MainActor
    func testFixMatchSwitchLibraryClearsStaleSelectionAndDisablesApply() throws {
        let target = MetadataCurationTarget(
            contentId: "movie:10",
            mediaType: "movie",
            title: "Dune",
            year: 2021,
            libraryId: 1,
            seriesId: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            status: "matched",
            posterUrl: nil,
            backdropUrl: nil,
            logoUrl: nil,
            folderPaths: [],
            fileNames: []
        )
        let vm = FixMatchViewModel(target: target)
        let candidateJSON = Data("""
        {
          "title": "Dune",
          "year": 2021,
          "content_type": "movie",
          "match_score": 84.4,
          "match_reasons": ["provider_sources", "exact_title", "imdb_id"],
          "sources": ["tmdb"],
          "provider_ids": { "tmdb": "438631" }
        }
        """.utf8)
        let candidate = try HTTPClient.makeJSONDecoder().decode(AdminMatchCandidate.self, from: candidateJSON)
        XCTAssertEqual(candidate.formattedMatchScore, "84%")
        XCTAssertEqual(candidate.formattedMatchReasons, ["Provider Sources", "Exact Title", "IMDb ID"])
        vm.selectedCandidate = candidate
        XCTAssertFalse(vm.canApply)

        vm.switchLibrary(to: 2)
        XCTAssertEqual(vm.selectedLibraryId, 2)
        XCTAssertNil(vm.selectedCandidate)
        XCTAssertTrue(vm.candidates.isEmpty)
        XCTAssertFalse(vm.canApply)

        // Clearing external IDs on manual search drops stale filename-hint provider IDs.
        vm.imdbIdText = "tt1160419"
        vm.tmdbIdText = "438631"
        vm.tvdbIdText = "999"
        vm.customProviders = [.init(key: "anilist", value: "123")]
        vm.hints = AdminMatchHints(title: "Dune", year: 2021,
            providerIds: ["imdb": vm.imdbIdText, "tmdb": vm.tmdbIdText, "tvdb": vm.tvdbIdText, "anilist": "123"])
        vm.editQuery("Another title")
        XCTAssertEqual(vm.imdbIdText, "")
        XCTAssertEqual(vm.tmdbIdText, "")
        XCTAssertEqual(vm.tvdbIdText, "")
        XCTAssertTrue(vm.customProviders.isEmpty)
        vm.imdbIdText = "tt1234567"
        vm.editQuery("User edit")
        XCTAssertEqual(vm.buildSearchRequest(libraryId: 2).imdbId, "tt1234567")
        vm.switchLibrary(to: 1)
        XCTAssertNil(vm.buildSearchRequest(libraryId: 1).imdbId)
        vm.cancelPendingWork()
    }

    @MainActor
    func testFixMatchExplainsAmbiguousLibraryFromValidationFields() throws {
        let json = Data("""
        {"type":"/problems/validation_failed","title":"Validation failed","status":422,
         "detail":"The request did not pass validation; see errors.",
         "errors":[{"location":"body","code":"invalid",
                    "detail":"library_id is required for items in multiple libraries"}]}
        """.utf8)
        let error = APIv2Error.problem(try JSONDecoder().decode(APIv2Problem.self, from: json))
        XCTAssertEqual(FixMatchViewModel.matchError(error, libraryId: nil), AppLanguage.string(.curationLibraryRequired))
        XCTAssertEqual(FixMatchViewModel.matchError(error, libraryId: 2), ErrorState(error).message)
    }

    func testCurationTargetCapabilitiesRejectNonVideoTypes() {
        let audiobook = MetadataCurationTarget(
            contentId: "audiobook:7",
            mediaType: "audiobook",
            title: "Project Hail Mary",
            year: 2021,
            libraryId: 3,
            seriesId: nil,
            seasonNumber: nil,
            episodeNumber: nil,
            status: "matched",
            posterUrl: nil,
            backdropUrl: nil,
            logoUrl: nil,
            folderPaths: [],
            fileNames: []
        )
        XCTAssertFalse(audiobook.supportsFixMatch)
        XCTAssertFalse(audiobook.supportsArtwork)
        XCTAssertFalse(audiobook.supportsEditMetadata)
        XCTAssertFalse(audiobook.supportsRefresh)
    }

    @MainActor
    func testIndividualLocksTagsAndLocalizedNumbers() throws {
        let data = Data(#"{"content_id":"movie:10","type":"movies","title":"Title","rating_imdb":8.175,"rating_tmdb":7.787999999999999,"locked_fields":[14,92]}"#.utf8)
        let item = try HTTPClient.makeJSONDecoder().decode(ItemDetail.self, from: data)
        let model = EditMetadataViewModel(target: .from(detail: item), preloadedDetail: item, locale: Locale(identifier: "fr_FR"))
        XCTAssertTrue(model.isMovie)
        XCTAssertTrue(model.isLocked(.poster))
        XCTAssertEqual(model.ratingImdb, "8,175")
        XCTAssertEqual(model.ratingTmdb, "7,788")
        XCTAssertTrue(model.buildPatch().isEmpty)
        model.pendingTags["genres"] = "Drama, Comedy, drama"
        XCTAssertTrue(model.hasUnsavedChanges)
        model.commitTags()
        model.ratingImdb = "8,25"
        model.setAllLocks(false)
        let patch = model.buildPatch()
        XCTAssertEqual(patch.genres, ["Drama", "Comedy"])
        XCTAssertEqual(patch.ratingImdb, .set(8.25))
        XCTAssertEqual(patch.ratingTmdb, .unchanged)
        XCTAssertEqual(patch.lockedFields, [92])
        // Another edit removed 92 and pinned the backdrop while this draft was open.
        XCTAssertEqual(model.reconciledLocks([92], latest: [14, 15]), [15])
        XCTAssertEqual(model.reconciledLocks([0, 14, 92], latest: [15, 99]), [0, 15, 99])
        // A server that takes single changes gets only the ones this draft made.
        XCTAssertEqual(model.lockChanges([92]).lock, [])
        XCTAssertEqual(model.lockChanges([92]).unlock, [2, 6, 14])
        XCTAssertEqual(MetadataFieldLock.lock(forFieldKey: "title", mediaType: " TVSHOWS "), .name)
        XCTAssertEqual(MetadataFieldLock.supportedLocks(for: "episodes").last, .still)
    }

    @MainActor
    func testCurationInvalidatesSharedAndScopedFilterVocabulary() throws {
        let detail = try JSONDecoder().decode(ItemDetail.self, from: Data(#"{"contentId":"edited","type":"movie","title":"Edited"}"#.utf8))
        let filters = APIv2CatalogFilters(genres: ["Old"], studios: [], networks: [], countries: [],
                                          contentRatings: [], originalLanguages: [], authors: [], narrators: [],
                                          series: [], technical: nil)
        let keys = [CacheKey.catalogFilters(libraryId: nil), CacheKey.catalogFilters(libraryId: 1),
                    CacheKey.catalogFilters(libraryId: 2, includeTechnical: false)]
        for key in keys { ResponseCache.shared.set(filters, for: key) }
        let token = ResponseCache.shared.writeToken
        MetadataCurationCache.invalidate(.from(detail: detail, libraryId: 1))
        for key in keys {
            XCTAssertNil(ResponseCache.shared.get(key, as: APIv2CatalogFilters.self))
            XCTAssertTrue(ResponseCache.shared.wasInvalidated(key, after: token))
        }
    }

    @MainActor
    func testRematchReplacesOnlyTheAffectedLibraryAndSurvivesRefit() throws {
        let router = AppRouter()
        let split = MetadataItemChangeEvent(contentId: "old", replacedByContentId: "split", seriesId: "old", libraryId: 2)
        XCTAssertNil(split.replacement(for: "old", library: nil))
        router.presentItemDetail(contentId: "old", libraryId: 1)
        router.itemDetailSeriesSelectionDidChange(SeriesDetailContext(seriesContentId: "old", episodeContentId: "part", seasonNumber: 1))
        router.presentItemDetail(contentId: "old", libraryId: 2)
        router.applyMetadataChange(split)
        XCTAssertEqual(router.visibleItemDetailRoutes, [.itemDetail(contentId: "old", libraryId: 1),
                                                      .itemDetail(contentId: "split", libraryId: 2)])
        router.goBackInItemDetail()
        router.applyMetadataChange(.init(contentId: "old", replacedByContentId: "new", seriesId: "old", libraryId: 1))
        router.presentsItemDetailFullWindow = true
        router.refitItemDetail()
        XCTAssertEqual(router.presentedItemDetail?.contentId, "new")
        XCTAssertNil(router.presentedItemDetail?.resumeContext)
    }

    @MainActor
    func testTranslationFollowsTheAcceptedJobAmongOtherLanguages() throws {
        let json = Data("""
        {"jobs":[
          {"id":"2","target_kind":"item","content_id":"movie","target_language":"es","status":"running"},
          {"id":"1","target_kind":"item","content_id":"movie","target_language":"fr","status":"completed","fields_done":3}
        ]}
        """.utf8)
        let jobs = try HTTPClient.makeJSONDecoder().decode(AdminMetadataTranslationJobsResponse.self, from: json).jobs
        XCTAssertEqual(MetadataRefreshCenter.match(jobs[1], in: jobs)?.fieldsDone, 3)
        XCTAssertNil(MetadataRefreshCenter.match(jobs[1], in: [jobs[0]]))
    }

    func testResetUsesOneScopedRequestAndStaleArtworkCannotFollowProfileSwitch() async throws {
        let stub = APIv2TestStub()
        let name = "MetadataTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { suite.removePersistentDomain(forName: name) }
        let tokens = TokenStore(keychain: SharedKeychain(service: name, accessGroup: nil),
                                defaults: SharedDefaults(suite: suite, standard: suite))
        await tokens.switchActiveServer(serverId: "test")
        await tokens.setServerUrl("https://metadata.example")
        _ = await tokens.saveTokens(accessToken: "test", refreshToken: "test")
        await tokens.setProfileId("original")
        let client = APIv2Client(http: HTTPClient(session: stub.makeSession(), tokenStore: tokens),
                                 tokenStore: tokens, isUpdateRequired: { false })
        let captured = await tokens.captureOrdinaryRequestAuth()
        let auth = try XCTUnwrap(captured)
        stub.reply(422, #"{"type":"validation","status":422,"title":"Invalid","detail":"Cannot reset"}"#)
        do {
            _ = try await client.refreshAdminItemMetadata(id: "movie", mode: .reset, libraryId: 2, auth: auth)
            XCTFail("Failed reset must surface the refusal")
        } catch { XCTAssertEqual(ErrorState(error).statusCode, 422) }
        XCTAssertEqual(stub.methods, ["POST"])
        XCTAssertEqual(stub.requestedPaths, ["/api/v2/admin/items/movie/refresh-metadata"])
        let body = try APIv2FixtureTestSupport.jsonObject(XCTUnwrap(stub.requests.first?.body))
        XCTAssertEqual(body["library_id"] as? String, "2")
        XCTAssertEqual(body["mode"] as? String, "reset")
        stub.reply(202, #"{"id":"accepted","kind":"refresh_item_metadata","state":"queued","terminal":false}"#,
                   headers: ["Retry-After": "8"])
        let job = try await client.refreshAdminItemMetadata(id: "movie", mode: .complete, libraryId: nil, auth: auth)
        XCTAssertEqual(job.retryAfter, 8)
        XCTAssertNil(try APIv2FixtureTestSupport.jsonObject(XCTUnwrap(stub.requests.last?.body))["library_id"])
        await tokens.setProfileId("other")
        do {
            _ = try await client.uploadAdminItemImage(id: "movie", slot: .poster,
                image: ValidatedUploadImage(data: Data([1]), mimeType: "image/jpeg", fileExtension: "jpg"), auth: auth)
            XCTFail("The upload belongs to the original profile")
        } catch is APIv2OwnerChangedBeforeDispatch {}
        XCTAssertEqual(stub.methods, ["POST", "POST"])
    }

    // MARK: - Helpers

    private func makeAccount(
        id: String,
        username: String,
        role: APIv2AccountRole,
        permissions: [String]?
    ) -> APIv2Account {
        APIv2Account(
            id: id,
            username: username,
            email: nil,
            role: role,
            permissions: permissions,
            downloadAllowed: true,
            impersonation: nil
        )
    }

    private func makeProfile(id: String, isPrimary: Bool, isChild: Bool) -> UserProfile {
        UserProfile(
            id: id,
            name: isPrimary ? "Main" : "Kids",
            avatarEmoji: nil,
            hasPin: false,
            isChild: isChild,
            isPrimary: isPrimary
        )
    }
}
#endif
