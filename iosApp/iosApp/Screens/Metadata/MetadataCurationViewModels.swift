#if os(iOS)
import Foundation

// MARK: - Fix Match ViewModel (iOS & iPadOS)

@MainActor
@Observable
final class FixMatchViewModel {
    struct CustomProviderEntry: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String
    }

    struct LibraryOption: Identifiable, Hashable {
        let id: Int
        let name: String
    }

    let target: MetadataCurationTarget

    private(set) var detail: ItemDetail?
    var hints: AdminMatchHints?
    private(set) var candidates: [AdminMatchCandidate] = []
    private(set) var isTruncated = false
    private(set) var isLoadingInitial = true
    private(set) var isSearching = false
    private(set) var isApplying = false
    private(set) var errorMessage: String?

    var queryText: String
    var yearText: String
    var imdbIdText: String = ""
    var tmdbIdText: String = ""
    var tvdbIdText: String = ""
    var customProviders: [CustomProviderEntry] = []
    var selectedCandidate: AdminMatchCandidate?

    /// Non-empty only when an acting admin opens Fix Match on an item whose
    /// files span multiple libraries.
    private(set) var libraryOptions: [LibraryOption] = []
    var selectedLibraryId: Int?
    /// Tracks which library scope produced the currently displayed `candidates`.
    /// Apply is blocked whenever the user switched libraries and results for
    /// that scope have not finished loading yet.
    private(set) var lastSearch: AdminMatchSearchRequest?
    private(set) var hasCompletedSearch = false
    private(set) var itemFiles: [AdminItemFile] = []

    private let access: MetadataAccess?
    @ObservationIgnored private var searchGeneration = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    init(target: MetadataCurationTarget, access: MetadataAccess? = nil) {
        self.target = target
        self.access = access
        self.queryText = target.title
        self.yearText = target.year.map(String.init) ?? ""
        self.selectedLibraryId = target.libraryId
    }

    var effectiveMediaType: String {
        if let detail { return MetadataCurationTarget.normalizedType(detail.type) }
        return target.mediaType
    }

    var isCurrentlyMatched: Bool {
        if let status = detail?.status { return status.lowercased() != "unmatched" }
        return target.isMatched
    }

    var currentDisplayTitle: String {
        if let detail, !detail.title.isEmpty { return detail.title }
        return target.displayTitle
    }

    var currentYear: Int? {
        detail?.year ?? target.year
    }

    var currentPosterUrl: String? {
        detail?.posterUrl ?? target.posterUrl
    }

    var currentExternalIdBadges: [(String, String)] {
        var badges: [(String, String)] = []
        if let imdb = detail?.imdbId, !imdb.isEmpty { badges.append((AppLanguage.string(.curationFieldImdbId), imdb)) }
        if let tmdb = detail?.tmdbId, !tmdb.isEmpty { badges.append((AppLanguage.string(.curationFieldTmdbId), tmdb)) }
        if let tvdb = detail?.tvdbId, !tvdb.isEmpty { badges.append((AppLanguage.string(.curationFieldTvdbId), tvdb)) }
        return badges
    }

    var localPaths: [String] {
        if !itemFiles.isEmpty {
            let scoped: [AdminItemFile]
            if let selectedLibraryId {
                let matching = itemFiles.filter { Int($0.libraryId) == selectedLibraryId }
                scoped = matching
            } else {
                scoped = itemFiles
            }
            return Array(Set(scoped.map(\.filePath))).sorted()
        }
        if let folders = detail?.folderPaths, !folders.isEmpty {
            return folders
        }
        if !target.folderPaths.isEmpty {
            return target.folderPaths
        }
        let versionFiles = (detail?.versions ?? []).compactMap(\.fileName).filter { !$0.isEmpty }
        return versionFiles.isEmpty ? target.fileNames : versionFiles
    }

    var canApply: Bool {
        selectedCandidate != nil
            && hasCompletedSearch
            && !isSearching
            && !isApplying
            && lastSearch == buildSearchRequest(libraryId: selectedLibraryId)
    }

    func loadInitial() async {
        let initialGeneration = searchGeneration
        isLoadingInitial = true
        defer { isLoadingInitial = false }
        errorMessage = nil

        guard let access else { return }
        detail = try? await SiloAPI.shared.itemDetail(contentId: target.contentId,
                                                     libraryId: target.libraryId, owner: access.auth)

        guard !Task.isCancelled, access.isCurrent else { return }
        if access.canEditArtwork {
            await loadMultiLibraryContext()
        }

        guard initialGeneration == searchGeneration, !Task.isCancelled else { return }
        await loadHintsAndSearch()
    }

    func switchLibrary(to newLibraryId: Int?) {
        guard !isApplying, selectedLibraryId != newLibraryId else { return }
        discardResults()
        selectedLibraryId = newLibraryId
        hints = nil
        queryText = target.title
        yearText = ""
        clearExternalIds()
        searchTask = Task { @MainActor [weak self] in
            await self?.loadHintsAndSearch()
        }
    }

    func loadHintsAndSearch() async {
        guard let access, access.isCurrent else { return }
        let gen = searchGeneration
        let scopeLibraryId = selectedLibraryId
        isSearching = true

        if let fetchedHints = try? await SiloAPI.shared.apiV2Client.adminItemMatchHints(
            id: target.contentId,
            libraryId: scopeLibraryId, auth: access.auth
        ) {
            guard !Task.isCancelled, gen == searchGeneration else { return }
            hints = fetchedHints
            if !fetchedHints.title.isEmpty {
                queryText = fetchedHints.title
            }
            yearText = fetchedHints.year > 0 ? String(fetchedHints.year) : ""
            imdbIdText = fetchedHints.providerIds["imdb"] ?? ""
            tmdbIdText = fetchedHints.providerIds["tmdb"] ?? ""
            tvdbIdText = fetchedHints.providerIds["tvdb"] ?? ""
            customProviders = fetchedHints.providerIds
                .filter { !["imdb", "tmdb", "tvdb"].contains($0.key.lowercased()) }
                .sorted { $0.key < $1.key }
                .map { CustomProviderEntry(key: $0.key, value: $0.value) }
        }

        guard !Task.isCancelled, gen == searchGeneration else { return }
        await runSearch(generation: gen, scopeLibraryId: scopeLibraryId)
    }

    private func clearExternalIds() {
        imdbIdText = ""
        tmdbIdText = ""
        tvdbIdText = ""
        customProviders = []
    }

    /// Drop scanner suggestions when the title changes, keeping deliberate edits.
    func editQuery(_ value: String) {
        if let hints, queryText != value {
            if imdbIdText == hints.providerIds["imdb"] { imdbIdText = "" }
            if tmdbIdText == hints.providerIds["tmdb"] { tmdbIdText = "" }
            if tvdbIdText == hints.providerIds["tvdb"] { tvdbIdText = "" }
            customProviders.removeAll { hints.providerIds[$0.key] == $0.value }
            self.hints = nil
        }
        queryText = value
        discardResults()
    }

    func discardResults() {
        cancelPendingWork()
        searchGeneration &+= 1
        isSearching = false
        candidates = []
        selectedCandidate = nil
        hasCompletedSearch = false
        errorMessage = nil
    }

    func triggerSearch() {
        guard !isApplying else { return }
        discardResults()
        let gen = searchGeneration
        let scopeLibraryId = selectedLibraryId
        searchTask = Task { @MainActor [weak self] in
            await self?.runSearch(generation: gen, scopeLibraryId: scopeLibraryId)
        }
    }

    func applyCandidate(_ candidate: AdminMatchCandidate) async -> String? {
        guard canApply, let access, access.isCurrent else { return nil }
        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        do {
            let request = AdminMatchApplyRequest(
                providerIds: candidate.providerIds,
                libraryId: lastSearch?.libraryId
            )
            let response = try await SiloAPI.shared.apiV2Client.applyAdminItemMatch(
                id: target.contentId,
                request: request, auth: access.auth
            )
            guard access.isCurrent else { return nil }
            // No provider had anything for these IDs, so the old match stands.
            guard response.updated else {
                errorMessage = AppLanguage.string(.curationRefreshFailed)
                return nil
            }
            MetadataCurationCache.invalidate(target, replacedBy: response.contentId, libraryId: selectedLibraryId)
            return response.contentId
        } catch {
            errorMessage = Self.matchError(error, libraryId: selectedLibraryId)
            return nil
        }
    }

    func applySelectedMatch() async -> String? {
        guard let candidate = selectedCandidate else { return nil }
        return await applyCandidate(candidate)
    }

    func addCustomProvider() {
        customProviders.append(CustomProviderEntry(key: "", value: ""))
    }

    func removeCustomProvider(id: UUID) {
        customProviders.removeAll { $0.id == id }
    }

    func cancelPendingWork() {
        searchTask?.cancel()
        searchTask = nil
    }

    // MARK: - Private

    private func runSearch(generation gen: Int, scopeLibraryId: Int?) async {
        guard let access, access.isCurrent else { return }
        let request = buildSearchRequest(libraryId: scopeLibraryId)
        guard request.title != nil || request.imdbId != nil || request.tmdbId != nil ||
              request.tvdbId != nil || !(request.providerIds?.isEmpty ?? true) else {
            guard gen == searchGeneration else { return }
            candidates = []
            selectedCandidate = nil
            lastSearch = request
            hasCompletedSearch = true
            isSearching = false
            return
        }

        isSearching = true
        errorMessage = nil
        do {
            let response = try await SiloAPI.shared.apiV2Client.searchAdminItemMatches(
                id: target.contentId,
                request: request, auth: access.auth
            )
            guard !Task.isCancelled, gen == searchGeneration else { return }
            guard request == buildSearchRequest(libraryId: selectedLibraryId) else {
                discardResults()
                return
            }
            candidates = response.candidates
            isTruncated = response.truncated
            lastSearch = request
            hasCompletedSearch = true
            selectedCandidate = response.candidates.first
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, gen == searchGeneration else { return }
            errorMessage = Self.matchError(error, libraryId: scopeLibraryId)
        }
        if gen == searchGeneration {
            isSearching = false
        }
    }

    static func matchError(_ error: Error, libraryId: Int?) -> String {
        // Search and Apply both report ambiguous scope on the request body.
        // The top-level problem detail is a generic validation message.
        if libraryId == nil, case APIv2Error.problem(let problem) = error,
           problem.errors?.contains(where: {
               $0.location == "body.library_id" || ($0.location == "body" && $0.detail.hasPrefix("library_id is required"))
           }) == true {
            return AppLanguage.string(.curationLibraryRequired)
        }
        return ErrorState(error).message
    }

    func buildSearchRequest(libraryId: Int?) -> AdminMatchSearchRequest {
        let detected = DetectedMatchQuery.parse(queryText)
        let trimmedImdb = imdbIdText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTmdb = tmdbIdText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTvdb = tvdbIdText.trimmingCharacters(in: .whitespacesAndNewlines)

        let imdb = detected.imdbId ?? (trimmedImdb.isEmpty ? nil : trimmedImdb)
        let tmdb = detected.tmdbId ?? (trimmedTmdb.isEmpty ? nil : trimmedTmdb)
        let tvdb = detected.tvdbId ?? (trimmedTvdb.isEmpty ? nil : trimmedTvdb)

        var customMap: [String: String] = [:]
        for entry in customProviders {
            let k = entry.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let v = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !k.isEmpty, !v.isEmpty { customMap[k] = v }
        }

        let parsedYear = Int(yearText.trimmingCharacters(in: .whitespacesAndNewlines))
        let validYear = (parsedYear != nil && (1880...2100).contains(parsedYear!)) ? parsedYear : nil

        return AdminMatchSearchRequest(
            title: detected.title,
            year: validYear,
            imdbId: imdb,
            tmdbId: tmdb,
            tvdbId: tvdb,
            providerIds: customMap.isEmpty ? nil : customMap,
            libraryId: libraryId.map(String.init),
            limit: 500
        )
    }

    private func loadMultiLibraryContext() async {
        guard let access, let profile = access.auth.profileId else { return }
        let identity = APIv2Client.requestIdentity(access.auth, profile: profile)
        async let filesFetch: [AdminItemFile]? = try? SiloAPI.shared.apiV2Client.adminItemFiles(id: target.contentId, auth: access.auth)
        async let librariesFetch: LibrariesResponse? = try? SiloAPI.shared.libraries(requestIdentity: identity)
        let (files, librariesResponse) = await (filesFetch, librariesFetch)

        guard let files, access.isCurrent, !Task.isCancelled else { return }
        itemFiles = files
        let distinctLibraryIds = Set(files.compactMap { Int($0.libraryId) })
        guard distinctLibraryIds.count > 1 else { return }

        let namesById = Dictionary(
            uniqueKeysWithValues: (librariesResponse?.libraries ?? []).map { ($0.id, $0.name) }
        )
        libraryOptions = distinctLibraryIds
            .sorted()
            .map { LibraryOption(id: $0, name: namesById[$0] ?? AppLanguage.string(.curationLibrary(LocaleFormat.integer($0)))) }

        if let currentLib = selectedLibraryId, distinctLibraryIds.contains(currentLib) {
            return
        }
        // A typed search may have started without scope before discovery finished.
        let needsSearch = isSearching || hasCompletedSearch || searchTask != nil
        selectedLibraryId = libraryOptions.first?.id
        if needsSearch { triggerSearch() }
    }
}

// MARK: - Choose Artwork ViewModel (iOS & iPadOS)

@MainActor
@Observable
final class ChooseArtworkViewModel {
    struct ProviderBucket: Identifiable, Equatable {
        let id: String
        let count: Int
    }

    let target: MetadataCurationTarget
    let availableSlots: [MetadataImageSlot]

    var activeSlot: MetadataImageSlot
    var language: String?
    var textlessOnly = false
    var activeProvider: String? = nil
    var selectedImage: AdminItemImage?

    private(set) var images: [AdminItemImage] = []
    private(set) var current = AdminCurrentImages(posterUrl: nil, backdropUrl: nil, logoUrl: nil)
    private(set) var providerErrors: [String: String] = [:]

    private(set) var isLoading = true
    private(set) var isApplying = false
    private(set) var isUploading = false
    var errorMessage: String?

    let access: MetadataAccess
    init(target: MetadataCurationTarget, access: MetadataAccess) {
        self.access = access
        self.target = target
        let slots = MetadataImageSlot.slots(forMediaType: target.mediaType)
        self.availableSlots = slots
        self.activeSlot = slots.first ?? .poster
    }

    var isBusy: Bool { isApplying || isUploading }

    var slotImages: [AdminItemImage] {
        images.filter { $0.type == activeSlot.rawValue }
    }

    var visibleImages: [AdminItemImage] {
        if textlessOnly && activeSlot != .logo {
            return slotImages.filter(\.isTextless)
        }
        if let language { return slotImages.filter { $0.language == language } }
        return slotImages
    }

    var providerBuckets: [ProviderBucket] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for img in slotImages {
            if counts[img.providerId] == nil {
                order.append(img.providerId)
                counts[img.providerId] = 0
            }
        }
        for img in visibleImages {
            counts[img.providerId, default: 0] += 1
        }
        return order.map { ProviderBucket(id: $0, count: counts[$0] ?? 0) }
    }

    var filteredImages: [AdminItemImage] {
        guard let activeProvider,
              providerBuckets.contains(where: { $0.id == activeProvider }) else {
            return visibleImages
        }
        return visibleImages.filter { $0.providerId == activeProvider }
    }

    var previewImage: AdminItemImage? {
        selectedImage ?? filteredImages.first(where: isCurrent) ?? slotImages.first(where: isCurrent)
    }

    func isCurrent(_ image: AdminItemImage) -> Bool {
        if image.isUploaded { return true }
        if let stored = current.storedPath(for: activeSlot), !stored.isEmpty, stored == image.originalUrl {
            return true
        }
        return false
    }

    var canApplySelection: Bool {
        guard let selectedImage, !isBusy else { return false }
        return !isCurrent(selectedImage)
    }

    func resetFiltersForSlotChange() {
        language = nil
        textlessOnly = false
        activeProvider = nil
        selectedImage = nil
    }

    func loadImages() async {
        isLoading = true
        errorMessage = nil
        do {
            let response = try await SiloAPI.shared.apiV2Client.adminItemImages(id: target.contentId, auth: access.auth)
            images = response.images
            current = response.current
            providerErrors = response.providerErrors
        } catch {
            errorMessage = ErrorState(error).message
        }
        isLoading = false
    }

    func applyImage(_ image: AdminItemImage) async -> Bool {
        guard access.isCurrent, !isBusy, !isCurrent(image) else { return false }
        isApplying = true
        errorMessage = nil
        defer { isApplying = false }

        do {
            let request = AdminImageApplyRequest(
                originalUrl: image.originalUrl,
                type: image.type,
                providerId: image.providerId
            )
            _ = try await SiloAPI.shared.apiV2Client.applyAdminItemImage(
                id: target.contentId,
                request: request, auth: access.auth
            )
            guard access.isCurrent else { return false }
            selectedImage = nil
            MetadataCurationCache.invalidate(target)
            return true
        } catch {
            errorMessage = ErrorState(error).message
            return false
        }
    }

    func upload(slot: MetadataImageSlot, load: @escaping @Sendable () async throws -> ValidatedUploadImage) async -> Bool {
        guard access.isCurrent, !isBusy else { return false }
        isUploading = true
        errorMessage = nil
        defer { isUploading = false }
        do {
            let image = try await Task.detached(priority: .userInitiated, operation: load).value
            guard access.isCurrent, !Task.isCancelled else { return false }
            _ = try await SiloAPI.shared.apiV2Client.uploadAdminItemImage(
                id: target.contentId, slot: slot, image: image, auth: access.auth)
            guard access.isCurrent else { return false }
            MetadataCurationCache.invalidate(target)
            return true
        } catch {
            errorMessage = ErrorState(error).message
            return false
        }
    }
}
#endif
