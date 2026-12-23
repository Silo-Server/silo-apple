#if os(iOS)
import SwiftUI

// MARK: - ViewModel

@MainActor
@Observable
final class EditMetadataViewModel {
    let access: MetadataAccess?
    var pendingTags: [String: String] = [:]
    let locale: Locale

    let target: MetadataCurationTarget

    private(set) var original: ItemDetail?
    private(set) var isLoading = true
    private var loadRevision = 0
    private(set) var isSaving = false
    var errorMessage: String?

    // Draft fields
    var title = ""
    var sortTitle = ""
    var originalTitle = ""
    var tagline = ""
    var overview = ""
    var contentRating = ""
    var yearText = ""
    var runtimeText = ""
    var seasonNumberText = ""
    var episodeNumberText = ""

    var releaseDate = ""
    var firstAirDate = ""
    var lastAirDate = ""
    var airDate = ""
    var airTime = ""
    var airTimezone = ""

    var ratingImdb = ""
    var ratingTmdb = ""
    var ratingRtCritic = ""
    var ratingRtAudience = ""

    var genres: [String] = []
    var studios: [String] = []
    var networks: [String] = []
    var countries: [String] = []

    var imdbId = ""
    var tmdbId = ""
    var tvdbId = ""

    // Field lock state
    private(set) var originalLocks: Set<MetadataFieldLock> = []
    /// Lock IDs stored on the server that this editor does not expose (e.g.
    /// `FieldCast=4`, `FieldCrew=5`, `FieldVideos=12`, or future server IDs).
    /// Always preserved when saving `locked_fields` so unrelated edits never
    /// silently wipe them.
    private(set) var preservedUnknownLockIds: Set<Int> = []
    var lockedFields: Set<MetadataFieldLock> = []
    /// Tracks explicit user lock toggles so auto-lock on edit respects manual unlock.
    private var explicitLockOverrides: Set<MetadataFieldLock> = []

    /// Initial rendered strings for floating-point rating fields so untouched
    /// scores never look dirty due to decimal formatting.
    private var initialRatingImdbText = ""
    private var initialRatingTmdbText = ""

    // AI Translation state
    var translateLanguage = ""
    var translateForce = false
    private(set) var isStartingTranslation = false
    var translationLanguageOptions: [PlaybackLanguageOption] {
        PlaybackLanguageOption.options(for: .catalogMetadataLanguage)
            .filter { $0.code != PlaybackPrefSentinel.originalLanguage }
    }

    init(target: MetadataCurationTarget, preloadedDetail: ItemDetail? = nil,
         access: MetadataAccess? = nil, locale: Locale = AppLanguage.formattingLocale) {
        self.access = access
        self.locale = locale
        self.target = target
        self.translateLanguage = PlaybackLanguageOption.options(for: .catalogMetadataLanguage)
            .first(where: { $0.code != PlaybackPrefSentinel.originalLanguage })?.code ?? "en"
        if let preloadedDetail {
            self.original = preloadedDetail
            self.isLoading = false
            populateDraft(from: preloadedDetail)
        }
    }

    var mediaType: String {
        if let original { return MetadataCurationTarget.normalizedType(original.type) }
        return target.mediaType
    }

    var isMovie: Bool { mediaType == "movie" }
    var isSeries: Bool { mediaType == "series" }
    var isSeason: Bool { mediaType == "season" }
    var isEpisode: Bool { mediaType == "episode" }
    var isMovieOrSeries: Bool { isMovie || isSeries }

    var supportedLocks: [MetadataFieldLock] {
        MetadataFieldLock.supportedLocks(for: mediaType, individualImages: access?.capabilities?.imageSlotLocks != false)
    }

    var effectiveLocks: Set<MetadataFieldLock> {
        effectiveLocks(for: computeFieldDiff())
    }

    var hasUnsavedChanges: Bool {
        guard original != nil else { return false }
        if pendingTags.values.contains(where: { !$0.trimmed.isEmpty }) { return true }
        let diff = computeFieldDiff()
        if !diff.patch.isEmpty || diff.validationError != nil { return true }
        return effectiveLocks(for: diff) != originalLocks
    }

    var validationError: String? {
        computeFieldDiff().validationError
    }

    func loadIfNeeded(afterTranslation: Bool = false) async {
        guard let access, access.isCurrent, !isSaving, original == nil || afterTranslation else { return }
        loadRevision += 1
        let revision = loadRevision
        isLoading = original == nil
        defer { if loadRevision == revision { isLoading = false } }
        errorMessage = nil
        do {
            let fetched = try await SiloAPI.shared.itemDetail(
                contentId: target.contentId,
                libraryId: target.libraryId, owner: access.auth
            )
            guard revision == loadRevision, access.isCurrent, !Task.isCancelled, !isSaving else { return }
            acceptSnapshot(fetched)
        } catch {
            guard revision == loadRevision, access.isCurrent, !Task.isCancelled else { return }
            errorMessage = ErrorState(error).message
        }
    }

    func acceptSnapshot(_ fetched: ItemDetail) {
        guard !hasUnsavedChanges else {
            errorMessage = AppLanguage.string(.curationTranslated(target.displayTitle))
            return
        }
        original = fetched
        populateDraft(from: fetched)
    }

    func isLocked(_ lock: MetadataFieldLock) -> Bool {
        effectiveLocks.contains(lock)
    }

    func toggleLock(_ lock: MetadataFieldLock) {
        let next = !isLocked(lock)
        explicitLockOverrides.insert(lock)
        if next {
            lockedFields.insert(lock)
        } else {
            lockedFields.remove(lock)
        }
    }

    func setAllLocks(_ locked: Bool) {
        for lock in supportedLocks {
            explicitLockOverrides.insert(lock)
            if locked {
                lockedFields.insert(lock)
            } else {
                lockedFields.remove(lock)
            }
        }
    }

    func buildPatch() -> AdminItemMetadataPatch {
        buildPatch(from: computeFieldDiff())
    }

    private func effectiveLocks(for diff: FieldDiffResult) -> Set<MetadataFieldLock> {
        var result = lockedFields
        for lock in diff.changedLocks where !explicitLockOverrides.contains(lock) {
            result.insert(lock)
        }
        return result
    }

    private func buildPatch(from diff: FieldDiffResult) -> AdminItemMetadataPatch {
        var patch = diff.patch
        let finalLocks = effectiveLocks(for: diff)
        // Editing an already locked group still asserts its lock at Save.
        if finalLocks != originalLocks || !diff.changedLocks.isEmpty {
            // Preserve lock IDs the server stores for non-edited groups (cast, crew, videos, …).
            let mergedIds = Set(finalLocks.map(\.rawValue)).union(preservedUnknownLockIds)
            patch.lockedFields = mergedIds.sorted()
        }
        return patch
    }

    func commitTag(_ field: String, to key: ReferenceWritableKeyPath<EditMetadataViewModel, [String]>) {
        let values = (pendingTags.removeValue(forKey: field) ?? "").split(separator: ",").map { String($0).trimmed }
        for value in values where !value.isEmpty && !self[keyPath: key].contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
            self[keyPath: key].append(value)
        }
    }

    func commitTags() {
        commitTag("genres", to: \.genres)
        commitTag("networks", to: \.networks)
        commitTag("studios", to: \.studios)
        commitTag("countries", to: \.countries)
    }

    /// The locks this draft sets and clears. Every other stored lock belongs to
    /// someone else's edit.
    func lockChanges(_ proposed: [Int]) -> (lock: Set<Int>, unlock: Set<Int>) {
        let intended = Set(proposed)
        let changed = intended.symmetricDifference(original?.lockedFields ?? [])
        let touched = changed.union(computeFieldDiff().changedLocks.map(\.rawValue))
        return (intended.intersection(touched), touched.subtracting(intended))
    }

    /// Servers without `lock_changes` replace the entire lock list and have no
    /// revision precondition. Apply just this draft's changes to the latest list.
    func reconciledLocks(_ proposed: [Int], latest: [Int]) -> [Int] {
        let changes = lockChanges(proposed)
        return Set(latest).subtracting(changes.unlock).union(changes.lock).sorted()
    }

    func save() async -> Bool {
        guard let access, access.isCurrent, !isSaving, !isStartingTranslation else { return false }
        commitTags()
        let diff = computeFieldDiff()
        if let validationError = diff.validationError {
            errorMessage = validationError
            return false
        }
        var patch = buildPatch(from: diff)
        guard !patch.isEmpty else { return true }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        do {
            if let locks = patch.lockedFields, access.capabilities?.lockChanges == true {
                let changes = lockChanges(locks)
                patch.lockedFields = nil
                patch.lockFields = changes.lock.isEmpty ? nil : changes.lock.sorted()
                patch.unlockFields = changes.unlock.isEmpty ? nil : changes.unlock.sorted()
            } else if let locks = patch.lockedFields {
                let fresh = try await SiloAPI.shared.itemDetail(contentId: target.contentId, libraryId: target.libraryId,
                                                               owner: access.auth)
                guard access.isCurrent, fresh.contentId == target.contentId else { throw HTTPError.requestIdentityChanged }
                patch.lockedFields = reconciledLocks(locks, latest: fresh.lockedFields ?? [])
            }
            _ = try await SiloAPI.shared.apiV2Client.updateAdminItemMetadata(
                id: target.contentId,
                patch: patch, auth: access.auth
            )
            guard access.isCurrent else { return false }
            MetadataCurationCache.invalidate(target)
            return true
        } catch {
            errorMessage = ErrorState(error).message
            return false
        }
    }

    func startTranslation() async -> Bool {
        guard let access, access.isCurrent, !hasUnsavedChanges, !isStartingTranslation,
              !isSaving, !translateLanguage.isEmpty else { return false }
        isStartingTranslation = true
        errorMessage = nil
        defer { isStartingTranslation = false }
        do {
            let job = try await SiloAPI.shared.apiV2Client.translateAdminItemMetadata(
                id: target.contentId,
                request: AdminTranslateMetadataRequest(targetLanguage: translateLanguage,
                                                       includeChildren: isSeries, force: translateForce),
                auth: access.auth
            )
            guard access.isCurrent, job.contentId == target.contentId, !job.id.isEmpty else {
                throw APIv2Error.incompleteCatalogRead
            }
            SessionConfiguration.shared.metadataJobs.track(job, target: target, access: access)
            return true
        } catch {
            errorMessage = ErrorState(error).message
            return false
        }
    }

    // MARK: - Private Helpers

    private func populateDraft(from detail: ItemDetail) {
        title = detail.title
        sortTitle = detail.sortTitle ?? ""
        originalTitle = detail.originalTitle ?? ""
        tagline = detail.tagline ?? ""
        overview = detail.overview ?? ""
        contentRating = detail.contentRating ?? ""
        yearText = (detail.year ?? 0) > 0 ? LocaleFormat.integer(detail.year!, locale: locale) : ""
        runtimeText = (detail.runtime ?? 0) > 0 ? LocaleFormat.integer(detail.runtime!, locale: locale) : ""
        seasonNumberText = detail.seasonNumber.map { LocaleFormat.integer($0, locale: locale) } ?? ""
        episodeNumberText = detail.episodeNumber.map { LocaleFormat.integer($0, locale: locale) } ?? ""

        releaseDate = detail.releaseDate ?? ""
        firstAirDate = detail.firstAirDate ?? ""
        lastAirDate = detail.lastAirDate ?? ""
        airDate = detail.airDate ?? ""
        airTime = detail.airTime ?? ""
        airTimezone = detail.airTimezone ?? ""

        ratingImdb = formatDecimal(detail.ratingImdb)
        ratingTmdb = formatDecimal(detail.ratingTmdb)
        initialRatingImdbText = ratingImdb
        initialRatingTmdbText = ratingTmdb
        ratingRtCritic = detail.ratingRtCritic.map { LocaleFormat.integer($0, locale: locale) } ?? ""
        ratingRtAudience = detail.ratingRtAudience.map { LocaleFormat.integer($0, locale: locale) } ?? ""

        genres = detail.genres ?? []
        studios = detail.studios ?? []
        networks = detail.networks ?? []
        countries = detail.countries ?? []

        imdbId = detail.imdbId ?? ""
        tmdbId = detail.tmdbId ?? ""
        tvdbId = detail.tvdbId ?? ""

        let rawLockIds = detail.lockedFields ?? []
        var known: Set<MetadataFieldLock> = []
        var unknown: Set<Int> = []
        for raw in rawLockIds {
            if let lock = MetadataFieldLock(rawValue: raw), supportedLocks.contains(lock) {
                known.insert(lock)
            } else {
                unknown.insert(raw)
            }
        }
        originalLocks = known
        preservedUnknownLockIds = unknown
        lockedFields = known
        explicitLockOverrides = []
    }

    private struct FieldDiffResult {
        var patch = AdminItemMetadataPatch()
        var changedLocks: Set<MetadataFieldLock> = []
        var validationError: String?
    }

    /// Single source of truth computing both the outgoing PATCH payload and
    /// the auto-locked field groups so the two can never drift apart.
    private func computeFieldDiff() -> FieldDiffResult {
        guard let orig = original else { return FieldDiffResult() }
        var result = FieldDiffResult()

        func markLock(_ field: String) {
            if let lock = MetadataFieldLock.lock(forFieldKey: field, mediaType: mediaType) {
                result.changedLocks.insert(lock)
            }
        }

        if title != orig.title {
            result.patch.title = title
            markLock("title")
        }
        if overview != (orig.overview ?? "") {
            result.patch.overview = overview
            markLock("overview")
        }

        if isMovieOrSeries {
            if sortTitle != (orig.sortTitle ?? "") {
                result.patch.sortTitle = sortTitle
                markLock("sort_title")
            }
            if originalTitle != (orig.originalTitle ?? "") {
                result.patch.originalTitle = originalTitle
                markLock("original_title")
            }
            if tagline != (orig.tagline ?? "") {
                result.patch.tagline = tagline
                markLock("tagline")
            }
            if contentRating != (orig.contentRating ?? "") {
                result.patch.contentRating = contentRating
                markLock("content_rating")
            }

            let yearDiff = diffZeroableInt(yearText, original: orig.year, fieldName: AppLanguage.string(.curationFieldYear))
            if let err = yearDiff.error { result.validationError = result.validationError ?? err }
            if let yearValue = yearDiff.value {
                result.patch.year = yearValue
                markLock("year")
            }

            if genres != (orig.genres ?? []) {
                result.patch.genres = genres
                markLock("genres")
            }
            if studios != (orig.studios ?? []) {
                result.patch.studios = studios
                markLock("studios")
            }
            if isSeries, networks != (orig.networks ?? []) {
                result.patch.networks = networks
                markLock("networks")
            }
            if countries != (orig.countries ?? []) {
                result.patch.countries = countries
                markLock("countries")
            }

            let imdbDiff = diffDouble(
                ratingImdb,
                initialText: initialRatingImdbText,
                original: orig.ratingImdb,
                fieldName: AppLanguage.string(.curationFieldRatingImdb)
            )
            if let err = imdbDiff.error { result.validationError = result.validationError ?? err }
            result.patch.ratingImdb = imdbDiff.patch
            if imdbDiff.patch.isChanged { markLock("rating_imdb") }

            let tmdbDiff = diffDouble(
                ratingTmdb,
                initialText: initialRatingTmdbText,
                original: orig.ratingTmdb,
                fieldName: AppLanguage.string(.curationFieldRatingTmdb)
            )
            if let err = tmdbDiff.error { result.validationError = result.validationError ?? err }
            result.patch.ratingTmdb = tmdbDiff.patch
            if tmdbDiff.patch.isChanged { markLock("rating_tmdb") }

            let criticDiff = diffInt(ratingRtCritic, original: orig.ratingRtCritic, fieldName: AppLanguage.string(.curationFieldRatingRtCritic))
            if let err = criticDiff.error { result.validationError = result.validationError ?? err }
            result.patch.ratingRtCritic = criticDiff.patch
            if criticDiff.patch.isChanged { markLock("rating_rt_critic") }

            let audienceDiff = diffInt(ratingRtAudience, original: orig.ratingRtAudience, fieldName: AppLanguage.string(.curationFieldRatingRtAudience))
            if let err = audienceDiff.error { result.validationError = result.validationError ?? err }
            result.patch.ratingRtAudience = audienceDiff.patch
            if audienceDiff.patch.isChanged { markLock("rating_rt_audience") }
        }

        if isMovie || isEpisode {
            let runtimeDiff = diffZeroableInt(runtimeText, original: orig.runtime, fieldName: AppLanguage.string(.curationFieldRuntime))
            if let err = runtimeDiff.error { result.validationError = result.validationError ?? err }
            if let runtimeValue = runtimeDiff.value {
                result.patch.runtime = runtimeValue
                markLock("runtime")
            }
        }

        if isMovie {
            result.patch.releaseDate = diffNullableString(releaseDate, original: orig.releaseDate)
            if result.patch.releaseDate.isChanged { markLock("release_date") }
        } else if isSeries {
            result.patch.firstAirDate = diffNullableString(firstAirDate, original: orig.firstAirDate)
            if result.patch.firstAirDate.isChanged { markLock("first_air_date") }
            result.patch.lastAirDate = diffNullableString(lastAirDate, original: orig.lastAirDate)
            if result.patch.lastAirDate.isChanged { markLock("last_air_date") }
            result.patch.airTime = diffNullableString(airTime, original: orig.airTime)
            if result.patch.airTime.isChanged { markLock("air_time") }
            result.patch.airTimezone = diffNullableString(airTimezone, original: orig.airTimezone)
            if result.patch.airTimezone.isChanged { markLock("air_timezone") }
        } else if isSeason || isEpisode {
            result.patch.airDate = diffNullableString(airDate, original: orig.airDate)
            if result.patch.airDate.isChanged { markLock("air_date") }
        }

        if isSeason || isEpisode {
            let seasonDiff = diffRequiredInt(seasonNumberText, original: orig.seasonNumber, fieldName: AppLanguage.string(.curationFieldSeasonNumber))
            if let err = seasonDiff.error { result.validationError = result.validationError ?? err }
            result.patch.seasonNumber = seasonDiff.value
        }
        if isEpisode {
            let epDiff = diffRequiredInt(episodeNumberText, original: orig.episodeNumber, fieldName: AppLanguage.string(.curationFieldEpisodeNumber))
            if let err = epDiff.error { result.validationError = result.validationError ?? err }
            result.patch.episodeNumber = epDiff.value
        }

        if isMovieOrSeries || isEpisode {
            if imdbId.trimmed != (orig.imdbId ?? "") { result.patch.imdbId = imdbId.trimmed }
            if tmdbId.trimmed != (orig.tmdbId ?? "") { result.patch.tmdbId = tmdbId.trimmed }
            if isSeries || isEpisode {
                if tvdbId.trimmed != (orig.tvdbId ?? "") { result.patch.tvdbId = tvdbId.trimmed }
            }
        }

        return result
    }

    private func diffNullableString(_ draft: String, original: String?) -> APIv2Patch<String> {
        let clean = draft.trimmed
        let orig = (original ?? "").trimmed
        guard clean != orig else { return .unchanged }
        return clean.isEmpty ? .clear : .set(clean)
    }

    private func diffDouble(
        _ draft: String,
        initialText: String,
        original: Double?,
        fieldName: String
    ) -> (patch: APIv2Patch<Double>, error: String?) {
        let clean = draft.trimmed
        if clean == initialText { return (.unchanged, nil) }
        if clean.isEmpty {
            return (original == nil ? .unchanged : .clear, nil)
        }
        guard let parsed = try? Double(clean, format: .number.grouping(.never).locale(locale), lenient: false), parsed.isFinite else {
            return (.unchanged, AppLanguage.string(.curationInvalidNumber(fieldName)))
        }
        if parsed == original { return (.unchanged, nil) }
        return (.set(parsed), nil)
    }

    /// Clearable nullable integer ratings (`rating_rt_critic`, `rating_rt_audience`).
    private func diffInt(
        _ draft: String,
        original: Int?,
        fieldName: String
    ) -> (patch: APIv2Patch<Int>, error: String?) {
        let clean = draft.trimmed
        if clean.isEmpty {
            return (original == nil ? .unchanged : .clear, nil)
        }
        guard let parsed = try? Int(clean, format: .number.grouping(.never).locale(locale), lenient: false) else {
            return (.unchanged, AppLanguage.string(.curationInvalidNumber(fieldName)))
        }
        if parsed == original { return (.unchanged, nil) }
        return (.set(parsed), nil)
    }

    /// Server non-nullable integer columns (`year`, `runtime`) where `0` clears
    /// the stored value (see `silo-server/internal/catalog/update.go`).
    private func diffZeroableInt(
        _ draft: String,
        original: Int?,
        fieldName: String
    ) -> (value: Int?, error: String?) {
        let orig = original ?? 0
        let clean = draft.trimmed
        if clean.isEmpty {
            return orig == 0 ? (nil, nil) : (0, nil)
        }
        guard let parsed = try? Int(clean, format: .number.grouping(.never).locale(locale), lenient: false), parsed >= 0 else {
            return (nil, AppLanguage.string(.curationInvalidNumber(fieldName)))
        }
        return parsed == orig ? (nil, nil) : (parsed, nil)
    }

    /// Server non-nullable structural numbers (`season_number`, `episode_number`)
    /// that cannot be cleared to NULL.
    private func diffRequiredInt(
        _ draft: String,
        original: Int?,
        fieldName: String
    ) -> (value: Int?, error: String?) {
        let clean = draft.trimmed
        if clean.isEmpty {
            return original == nil ? (nil, nil) : (nil, AppLanguage.string(.curationInvalidNumber(fieldName)))
        }
        guard let parsed = try? Int(clean, format: .number.grouping(.never).locale(locale), lenient: false), parsed >= 0 else {
            return (nil, AppLanguage.string(.curationInvalidNumber(fieldName)))
        }
        return parsed == original ? (nil, nil) : (parsed, nil)
    }

    private func formatDecimal(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "" }
        return LocaleFormat.trimmed(value, maxFractionDigits: 6, locale: locale)
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

private extension MetadataFieldLock {
    var title: LocalizedStringResource {
        switch self {
        case .name: .curationTitles
        case .overview: .curationOverview
        case .genres: .curationFieldGenres
        case .studios: .curationStudios
        case .rating: .curationRatings
        case .runtime: .curationFieldRuntime
        case .tags: .curationCountries
        case .contentRating: .curationFieldContentRating
        case .images: .curationAllImages
        case .airSchedule: .curationSchedule
        case .releaseDates: .curationDates
        case .poster: .curationPoster
        case .backdrop: .curationBackdrop
        case .logo: .curationLogo
        case .still: .curationStill
        }
    }
}

struct EditMetadataSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: EditMetadataViewModel
    @State private var discard = false
    @State private var reset = false
    private let access: MetadataAccess
    private var jobs: MetadataRefreshCenter { SessionConfiguration.shared.metadataJobs }
    private var busy: Bool { model.isSaving || model.isStartingTranslation }

    init(target: MetadataCurationTarget, access: MetadataAccess) {
        self.access = access
        _model = State(initialValue: EditMetadataViewModel(target: target, access: access))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let error = model.errorMessage, model.original == nil {
                    Text(error).foregroundStyle(Color.siloErrorInk)
                    Button(.commonRetry) { Task { await model.loadIfNeeded() } }
                }
                if model.isLoading {
                    ProgressView()
                } else if model.original != nil {
                    general
                    if model.isMovieOrSeries { tags }
                    datesAndRatings
                    if model.isMovieOrSeries || model.isEpisode { externalIds }
                    Section {
                        NavigationLink {
                            Form { lockSection }
                                .statusColumnSheetWidth()
                                .navigationTitle(Text(.curationSectionFieldLocks))
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            LabeledContent {
                                Text(.curationLockedCount(model.effectiveLocks.count))
                            } label: {
                                Label(.curationSectionFieldLocks, systemImage: "lock")
                            }
                        }
                    } footer: { Text(.curationLockFooter) }
                    if AICapabilities.shared.metadataEnabled { translation }
                    Section {
                        Button(.curationResetToProviderButton, role: .destructive) { reset = true }
                            .disabled(access.capabilities?.itemMetadataReset == false)
                        if access.capabilities?.itemMetadataReset == false { Text(.curationResetUnsupported) }
                    }
                }
            }
            .statusColumnSheetWidth()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Text(.curationEditMetadataTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if model.hasUnsavedChanges { discard = true } else { dismiss() }
                    } label: {
                        Label(.commonCancel, systemImage: "xmark")
                    }
                    .labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task {
                            if await model.save() {
                                jobs.show(AppLanguage.string(.curationMetadataSavedToast))
                                dismiss()
                            }
                        }
                    } label: {
                        Label(.commonSave, systemImage: "checkmark")
                    }
                    .labelStyle(.iconOnly)
                    .disabled(!model.hasUnsavedChanges)
                }
            }
            .disabled(busy)
            .overlay { if busy { ProgressView() } }
        }
        .interactiveDismissDisabled(model.hasUnsavedChanges || busy)
        .task { await model.loadIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: .metadataItemDidChange)) { note in
            guard let event = note.object as? MetadataItemChangeEvent, event.translationCompleted,
                  event.contentId == model.target.contentId else { return }
            Task { await model.loadIfNeeded(afterTranslation: true) }
        }
        .alert(Text(.curationNotice), isPresented: Binding(
            get: { model.errorMessage != nil && model.original != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) { Button(.commonDone, role: .cancel) {} } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog(Text(.curationDiscardChangesTitle), isPresented: $discard, titleVisibility: .visible) {
            Button(.curationDiscardChangesButton, role: .destructive) { dismiss() }
            Button(.curationKeepEditingButton, role: .cancel) {}
        } message: { Text(.curationDiscardChangesMessage) }
        .alert(Text(.curationResetAlertTitle), isPresented: $reset) {
            Button(.curationResetAlertConfirm, role: .destructive) {
                jobs.refresh(model.target, mode: .reset, access: access)
                dismiss()
            }
            Button(.commonCancel, role: .cancel) {}
        } message: { Text(.curationResetAlertMessage) }
    }

    @ViewBuilder private var general: some View {
        Section {
            field(.curationFieldTitle, $model.title)
            if model.isMovieOrSeries {
                field(.curationFieldSortTitle, $model.sortTitle)
                field(.curationFieldOriginalTitle, $model.originalTitle)
                field(.curationFieldContentRating, $model.contentRating)
            } else {
                field(.curationFieldSeasonNumber, $model.seasonNumberText).keyboardType(.numberPad)
                if model.isEpisode { field(.curationFieldEpisodeNumber, $model.episodeNumberText).keyboardType(.numberPad) }
            }
        }
        Section {
            if model.isMovieOrSeries {
                TextField(text: $model.tagline, axis: .vertical) { Text(.curationFieldTagline) }
                    .font(.headline)
            }
            TextField(text: $model.overview, axis: .vertical) { Text(.curationFieldOverview) }
                .lineLimit(2...)
        } header: {
            Text(model.isMovieOrSeries ? LocalizedStringResource.curationOverview : .curationFieldOverview)
        }
    }

    @ViewBuilder private var datesAndRatings: some View {
        Section {
            if model.isMovieOrSeries { field(.curationFieldYear, $model.yearText).keyboardType(.numberPad) }
            if model.isMovie || model.isEpisode { field(.curationFieldRuntime, $model.runtimeText).keyboardType(.numberPad) }
            if model.isMovie {
                date(.curationFieldReleaseDate, $model.releaseDate)
            } else if model.isSeries {
                date(.curationFieldFirstAirDate, $model.firstAirDate)
                date(.curationFieldLastAirDate, $model.lastAirDate)
                field(.curationFieldAirTime, $model.airTime)
                field(.curationFieldAirTimezone, $model.airTimezone).autocorrectionDisabled()
            } else {
                date(.curationFieldAirDate, $model.airDate)
            }
        } header: { Text(.curationDates) }
        if model.isMovieOrSeries {
            Section {
                field(.curationFieldRatingImdb, $model.ratingImdb).keyboardType(.decimalPad)
                field(.curationFieldRatingTmdb, $model.ratingTmdb).keyboardType(.decimalPad)
                field(.curationFieldRatingRtCritic, $model.ratingRtCritic).keyboardType(.numberPad)
                field(.curationFieldRatingRtAudience, $model.ratingRtAudience).keyboardType(.numberPad)
            } header: { Text(.curationRatings) }
        }
    }

    private var externalIds: some View {
        Section {
            field(.curationFieldImdbId, $model.imdbId)
            field(.curationFieldTmdbId, $model.tmdbId)
            if !model.isMovie { field(.curationFieldTvdbId, $model.tvdbId) }
        } header: { Text(.curationSectionExternalIds) }
        .autocorrectionDisabled().textInputAutocapitalization(.never)
    }

    private func field(_ label: LocalizedStringResource, _ text: Binding<String>) -> some View {
        LabeledContent {
            TextField(text: text, prompt: Text("—"), axis: .vertical) { Text(label) }
                .multilineTextAlignment(.trailing)
                .foregroundStyle(.primary)
        } label: {
            Text(label).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
        }
    }

    private func date(_ label: LocalizedStringResource, _ value: Binding<String>) -> some View {
        // Date-only values can fall on days skipped by a local time zone.
        let selection = Binding<Date>(
            get: { DetailDateFormatting.calendarDate(value.wrappedValue, in: .gmt) ?? Date() },
            set: { day in
                value.wrappedValue = day.formatted(.iso8601.year().month().day())
            }
        )
        return LabeledContent {
            if value.wrappedValue.isEmpty {
                Button(.curationAddedValue) {
                    value.wrappedValue = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
                }
                    .buttonStyle(.borderless)
            } else {
                HStack {
                    if DetailDateFormatting.calendarDate(value.wrappedValue, in: .gmt) != nil {
                        DatePicker(selection: selection, displayedComponents: .date) { Text(label) }
                            .environment(\.timeZone, .gmt)
                            .labelsHidden()
                    } else {
                        Text(verbatim: value.wrappedValue)
                    }
                    Button {
                        value.wrappedValue = ""
                    } label: {
                        Label(.curationRemoveValue(AppLanguage.string(label)), systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                }
            }
        } label: { Text(label) }
    }

    private var tags: some View {
        Section {
            tokens(.curationFieldGenres, "genres", \.genres)
            tokens(.curationFieldStudios, "studios", \.studios)
            if model.isSeries { tokens(.curationFieldNetworks, "networks", \.networks) }
            tokens(.curationFieldCountries, "countries", \.countries)
        } header: { Text(.curationSectionTags) }
    }

    private func tokens(_ label: LocalizedStringResource, _ name: String,
                        _ key: ReferenceWritableKeyPath<EditMetadataViewModel, [String]>) -> some View {
        let values = model[keyPath: key]
        let pending = Binding(get: { model.pendingTags[name] ?? "" }, set: { model.pendingTags[name] = $0 })
        return NavigationLink {
            List {
                Section {
                    HStack {
                        TextField(text: pending) { Text(.curationAddTagPlaceholder) }
                            .onSubmit { model.commitTag(name, to: key) }
                        Button(.curationAddedValue) { model.commitTag(name, to: key) }
                            .buttonStyle(.borderless)
                            .disabled(pending.wrappedValue.trimmed.isEmpty)
                    }
                }
                Section {
                    ForEach(Array(model[keyPath: key].enumerated()), id: \.offset) { _, value in
                        Text(value)
                    }
                    .onDelete { model[keyPath: key].remove(atOffsets: $0) }
                }
            }
            .statusColumnSheetWidth()
            .navigationTitle(Text(label))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { EditButton() }
            .onDisappear { model.commitTag(name, to: key) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                if !values.isEmpty {
                    Text(values.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    private var lockSection: some View {
        Section {
            let all = model.supportedLocks.allSatisfy(model.isLocked)
            Button { model.setAllLocks(!all) } label: {
                Text(all ? LocalizedStringResource.curationUnlockAllAction : .curationLockAllAction)
            }
            ForEach(model.supportedLocks) { lock in
                Toggle(isOn: Binding(get: { model.isLocked(lock) }, set: { value in
                    if value != model.isLocked(lock) { model.toggleLock(lock) }
                })) { Text(lock.title) }.tint(.siloSwitchOn)
            }
        } footer: { Text(.curationLocksManagerFooter) }
    }

    private var translation: some View {
        Section {
            Text(model.isSeries ? LocalizedStringResource.curationTranslateBodySeries
                 : (model.isMovie ? .curationTranslateBodyMovie : .curationTranslateBodyOther))
            Picker(selection: $model.translateLanguage) {
                ForEach(model.translationLanguageOptions) { language in Text(language.label).tag(language.code) }
            } label: { Text(.curationTranslateLanguageLabel) }
            Toggle(isOn: $model.translateForce) { Text(.curationTranslateForceLabel) }.tint(.siloSwitchOn)
            if let job = jobs.translations[model.target.contentId] {
                ProgressView { Text(job.progressMessage ?? AppLanguage.string(.curationTranslating(model.target.displayTitle))) }
            } else {
                Button(.curationTranslateStartButton) {
                    Task { if await model.startTranslation() { dismiss() } }
                }.disabled(model.hasUnsavedChanges)
            }
        } header: { Text(.curationSectionTranslate) }
    }
}
#endif
