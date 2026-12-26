import Foundation
import Observation
import SwiftUI

// MARK: - Shared row previews

extension APIv2ProfileSectionSetting {
    @MainActor
    func previewTitle(resolved: ResolvedSection?, locale: Locale) -> String {
        let title = resolved?.displayTitle(in: locale).trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { return title }
        return displayTitle
    }
}

extension ResolvedSection {
    struct PreviewArtwork {
        let url: String
        let thumbhash: String?
        let hidesSpoiler: Bool
    }

    @MainActor
    func previewArtworks(limit: Int) -> [PreviewArtwork] {
        if holdsCollections {
            return collections.prefix(limit).compactMap { collection in
                guard let url = collection.posterUrl, !url.isEmpty else { return nil }
                return PreviewArtwork(url: url, thumbhash: collection.posterThumbhash, hidesSpoiler: false)
            }
        }
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        return items.prefix(limit).compactMap { item in
            let usePoster = item.posterUrl?.isEmpty == false
            guard let url = usePoster ? item.posterUrl : item.backdropUrl, !url.isEmpty else { return nil }
            let isStill = usePoster ? item.posterIsEpisodeStill : item.backdropIsEpisodeStill
            let hides = item.isEpisodeItem && spoilers.hidesImage(
                for: EpisodeWatchState(sectionItem: item), isEpisodeStill: isStill
            )
            let thumbhash = usePoster ? item.posterThumbhash : item.backdropThumbhash
            return PreviewArtwork(url: url, thumbhash: hides ? nil : thumbhash, hidesSpoiler: hides)
        }
    }

    @MainActor
    func previewItemCountText(locale: Locale) -> String? {
        let count = holdsCollections ? collections.count : (totalCount ?? items.count)
        guard count > 0 else { return nil }
        return AppLanguage.string(
            .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
            locale: locale
        )
    }
}

/// Drives in-place Home and Library section arrangement (iOS Zoom-Out Shelf
/// Mode, tvOS Skyline Grab & Slide, and Settings → Home Sections). Edits the
/// acting profile's layout on the server so order, visibility, and added rows
/// follow the profile across devices. Each change saves immediately through a
/// serialized chain, reverting only if the server refuses and no newer edit
/// is queued.
@Observable
@MainActor
final class HomeSectionsEditorModel {
    enum Phase: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    struct ServerCollectionOption: Identifiable, Hashable, Sendable {
        let collectionId: String
        let title: String
        let libraryId: Int
        let libraryName: String
        let itemCount: Int
        let posterUrl: String?
        let posterThumbhash: String?
        let isUserCollection: Bool

        var id: String { "\(isUserCollection ? "user" : "lib"):\(collectionId)" }
    }

    let scope: ProfileSectionsScope

    private struct DragCrossing: Equatable {
        let neighborId: String
        let movedUp: Bool
    }

    private struct DragPlacement: Equatable {
        let movedId: String
        /// Reduced net adjacent crossings in the current drag; reversing a swap
        /// pops the matching crossing, and an empty stack clears the draft.
        let crossings: [DragCrossing]
        let anchorAfterId: String?
        let anchorBeforeId: String?
        /// True when the net drag direction is downward past `anchorBeforeId`,
        /// so replay prefers placing it after `anchorBeforeId` rather than
        /// before `anchorAfterId`.
        let preferBeforeAnchor: Bool
        let fallbackIndex: Int
    }

    private(set) var phase: Phase = .loading
    /// Committed rows in display order, hidden rows included.
    private var committedRows: [APIv2ProfileSectionSetting] = []
    /// Live single-row drag placement projected onto `committedRows` using the
    /// same rule as `commitDraggedOrder()`, so an earlier rejected reorder never
    /// lingers in either the drag preview or the committed save.
    private var activeDragPlacement: DragPlacement?
    /// Every row of the profile in display order, hidden rows included.
    var rows: [APIv2ProfileSectionSetting] {
        guard let placement = activeDragPlacement else { return committedRows }
        return Self.applyingDragPlacement(placement, to: committedRows)
    }
    private(set) var hasLoadedFromServer = false
    private(set) var saveError: String?
    private(set) var isSaving = false
    private(set) var isResetting = false
    var canEditLayout: Bool {
        phase == .loaded && !isResetting
    }
    var canResetToServerDefault: Bool {
        auth != nil && !isResetting && !isRefreshing && phase == .loaded
    }
    private(set) var isRefreshing = false

    // Add Row picker catalog data
    private(set) var recipeCatalog: APIv2RecipeCatalog = .curatedFallback
    private(set) var personalCollections: [UserCollection] = []
    private(set) var serverCollections: [ServerCollectionOption] = []
    private(set) var availableLibraries: [Library] = []
    private(set) var isLoadingPickerCatalog = false
    private(set) var personalCollectionsError: String?
    private(set) var serverCollectionsError: String?
    @ObservationIgnored private var hasLoadedPickerCatalog = false
    @ObservationIgnored private var pickerCatalogIdentity: HTTPRequestIdentity?
    /// Whether `recipeCatalog` came from a successful server read, and for
    /// which server and profile. Tracked apart from the combined picker state
    /// so a failed refresh of another part doesn't discard valid recipes.
    @ObservationIgnored private var hasServerRecipeCatalog = false
    @ObservationIgnored private var recipeCatalogIdentity: HTTPRequestIdentity?
    @ObservationIgnored private var pickerCatalogCacheToken: UInt64 = 0

    @ObservationIgnored private let api: SiloAPI
    @ObservationIgnored private let newID: () -> String
    @ObservationIgnored private let requestIdentity: @MainActor () -> HTTPRequestIdentity?
    @ObservationIgnored private var auth: CapturedOrdinaryRequestAuth?
    @ObservationIgnored private var saved: [APIv2SectionOverride] = []
    @ObservationIgnored private var confirmedRows: [APIv2ProfileSectionSetting] = []
    @ObservationIgnored private var saveChain: Task<Void, Never>?
    @ObservationIgnored private var quickActionChain: Task<Void, Never>?
    @ObservationIgnored private var quickActionGeneration = 0
    @ObservationIgnored var onLoadWaitingForQuickActions: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingSaveCount = 0
    @ObservationIgnored private var saveFailureCount = 0
    @ObservationIgnored private var acknowledgedFailureCount = 0
    @ObservationIgnored private var editGeneration = 0
    @ObservationIgnored private var dragGeneration = 0
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var pickerLoadGeneration = 0

    private struct PendingEdit {
        let generation: Int
        let applyTo: ([APIv2ProfileSectionSetting]) -> [APIv2ProfileSectionSetting]?
    }
    @ObservationIgnored private var pendingEdits: [PendingEdit] = []
    @ObservationIgnored private var pendingEditsIdentity: HTTPRequestIdentity?

    init(
        scope: ProfileSectionsScope = .home,
        api: SiloAPI = .shared,
        newID: @escaping () -> String = { UUID().uuidString.lowercased() },
        requestIdentity: @escaping @MainActor () -> HTTPRequestIdentity? = HTTPRequestIdentity.activeProfile
    ) {
        self.scope = scope
        self.api = api
        self.newID = newID
        self.requestIdentity = requestIdentity
    }

    var visibleRows: [APIv2ProfileSectionSetting] {
        rows.filter { !$0.hidden }
    }

    var hiddenRows: [APIv2ProfileSectionSetting] {
        rows.filter(\.hidden)
    }

    /// Seeds instant preview rows from already-loaded feed sections so entering
    /// Customize Mode never flashes a blank loading spinner before the server
    /// settings response arrives. Edits remain gated until `load()` completes.
    func seedPreviewRowsIfEmpty(from sections: [ResolvedSection], locale: Locale) {
        guard committedRows.isEmpty, !hasLoadedFromServer, phase == .loading, !sections.isEmpty else { return }
        committedRows = sections.enumerated().map { index, section in
            APIv2ProfileSectionSetting(
                id: section.id,
                sectionType: section.sectionType,
                title: section.displayTitle(in: locale),
                defaultTitle: section.title,
                featured: section.isFeatured,
                itemLimit: section.items.count,
                hidden: false,
                isCustom: false,
                customized: false,
                position: index,
                config: nil
            )
        }
    }

    private var scopeCacheKey: String {
        switch scope {
        case .home: CacheKey.homeSections
        case .library(let libraryId): CacheKey.librarySections(libraryId)
        }
    }

    /// Reads the layout once every queued quick action and save has landed.
    /// Returns `true` only when this call fetched and applied fresh server state.
    @discardableResult
    func load() async -> Bool {
        var quickGen: Int
        repeat {
            quickGen = quickActionGeneration
            if quickActionChain != nil {
                onLoadWaitingForQuickActions?()
            }
            await quickActionChain?.value
        } while quickGen != quickActionGeneration && !Task.isCancelled
        guard !Task.isCancelled else { return false }
        return await loadUnlocked()
    }

    @discardableResult
    private func loadUnlocked() async -> Bool {
        var generation: Int
        repeat {
            generation = editGeneration
            await saveChain?.value
        } while generation != editGeneration
        guard !Task.isCancelled else { return false }
        loadGeneration += 1
        let myLoadGen = loadGeneration
        let startIdentity = requestIdentity()
        phase = .loading
        if saveFailureCount <= acknowledgedFailureCount {
            saveError = nil
        }
        isRefreshing = true
        defer {
            if loadGeneration == myLoadGen {
                isRefreshing = false
            }
        }
        // Retry if another surface invalidates this scope's cache while the
        // read is in flight, so even an initial load never publishes a stale
        // pre-invalidation layout.
        for attempt in 0..<3 {
            let startCacheToken = ResponseCache.shared.writeToken
            do {
                let layout = try await api.profileLayout(scope: scope)
                guard !Task.isCancelled,
                      loadGeneration == myLoadGen,
                      generation == editGeneration,
                      requestIdentity() == startIdentity else {
                    return false
                }
                if ResponseCache.shared.wasInvalidated(scopeCacheKey, after: startCacheToken) {
                    if attempt < 2 {
                        continue
                    }
                    let message = ErrorState(URLError(.cannotLoadFromNetwork)).message
                    phase = .failed(message)
                    saveError = message
                    return false
                }
                auth = layout.auth
                saved = layout.saved
                confirmedRows = layout.rows
                activeDragPlacement = nil
                hasLoadedFromServer = true
                if saveFailureCount <= acknowledgedFailureCount {
                    saveError = nil
                }
                phase = .loaded
                if pendingEditsIdentity == startIdentity, !pendingEdits.isEmpty {
                    let rebased = Self.reapply(pendingEdits, to: layout.rows)
                    committedRows = rebased
                    if rebased != confirmedRows {
                        pendingSaveCount += 1
                        let previous = saveChain
                        let task = Task { @MainActor in
                            defer { self.pendingSaveCount = max(0, self.pendingSaveCount - 1) }
                            await previous?.value
                            await self.saveCurrentRows()
                        }
                        saveChain = task
                    } else {
                        pendingEdits.removeAll()
                        pendingEditsIdentity = nil
                    }
                } else {
                    pendingEdits.removeAll()
                    pendingEditsIdentity = nil
                    committedRows = layout.rows
                }
                return true
            } catch {
                guard !(error is CancellationError),
                      !Task.isCancelled,
                      loadGeneration == myLoadGen,
                      generation == editGeneration,
                      requestIdentity() == startIdentity else { return false }
                let message = ErrorState(error).message
                phase = .failed(message)
                saveError = message
                return false
            }
        }
        return false
    }

    /// Loads recipes, personal collections, and server collections for the `+ Add Row` picker.
    func loadPickerCatalogIfNeeded(force: Bool = false) async {
        let currentIdentity = requestIdentity()
        let collectionsInvalidated = hasLoadedPickerCatalog
            && ResponseCache.shared.wasInvalidated(CacheKey.collections, after: pickerCatalogCacheToken)
        // A refreshed library list is written to the cache without an
        // invalidation, so also compare the cached list with the one loaded.
        // Compare names too, so a renamed library shows its new name.
        let libraryKey: (Library) -> String = { "\($0.id)\u{1F}\($0.name)" }
        let cachedLibraryKeys = (ResponseCache.shared.get(CacheKey.userLibraries) as LibrariesResponse?)?
            .libraries.map(libraryKey)
        let librariesChanged = hasLoadedPickerCatalog && (
            ResponseCache.shared.wasInvalidated(CacheKey.userLibraries, after: pickerCatalogCacheToken)
                || (cachedLibraryKeys.map { $0 != availableLibraries.map(libraryKey) } ?? false)
        )
        guard force
            || !hasLoadedPickerCatalog
            || pickerCatalogIdentity != currentIdentity
            || collectionsInvalidated
            || librariesChanged else { return }
        pickerLoadGeneration += 1
        let myGen = pickerLoadGeneration
        let startIdentity = currentIdentity
        isLoadingPickerCatalog = true
        defer {
            if pickerLoadGeneration == myGen {
                isLoadingPickerCatalog = false
            }
        }

        for attempt in 0..<3 {
            let startCacheToken = ResponseCache.shared.writeToken

            async let recipesResult: Result<APIv2RecipeCatalog, Error> = {
                do { return .success(try await api.sectionRecipeCatalog()) }
                catch { return .failure(error) }
            }()
            async let personalResult: Result<CollectionsResponse, Error> = {
                do { return .success(try await api.collections()) }
                catch { return .failure(error) }
            }()
            async let librariesResult: Result<LibrariesResponse, Error> = {
                do {
                    return .success(try await StartupContentPrefetcher.fetchUserLibraries(reusingRecent: !force && attempt == 0))
                } catch {
                    return .failure(error)
                }
            }()

            let (fetchedRecipes, fetchedPersonal, fetchedLibraries) = await (recipesResult, personalResult, librariesResult)
            guard !Task.isCancelled, pickerLoadGeneration == myGen, requestIdentity() == startIdentity else { return }

            var allSucceeded = true
            let nextRecipeCatalog: APIv2RecipeCatalog
            let nextHasServerRecipeCatalog: Bool
            switch fetchedRecipes {
            case .success(let catalog) where !catalog.categories.isEmpty:
                nextRecipeCatalog = catalog
                nextHasServerRecipeCatalog = true
            case .success:
                nextRecipeCatalog = .curatedFallback
                nextHasServerRecipeCatalog = true
            case .failure:
                // Keep the previous catalog only if it came from this server and profile.
                let keepsPrevious = hasServerRecipeCatalog && recipeCatalogIdentity == startIdentity
                nextRecipeCatalog = keepsPrevious ? recipeCatalog : .curatedFallback
                nextHasServerRecipeCatalog = keepsPrevious
                allSucceeded = false
            }

            let nextPersonalCollections: [UserCollection]
            let nextPersonalError: String?
            switch fetchedPersonal {
            case .success(let response):
                nextPersonalCollections = response.collections ?? []
                nextPersonalError = nil
            case .failure(let error):
                nextPersonalCollections = []
                nextPersonalError = ErrorState(error).message
                allSucceeded = false
            }

            let nextAvailableLibraries: [Library]
            let nextServerCollections: [ServerCollectionOption]
            let nextServerError: String?
            switch fetchedLibraries {
            case .success(let response):
                let libraries = response.libraries
                nextAvailableLibraries = libraries
                let librariesForCollections: [Library]
                if case .library(let scopedLibraryId) = scope {
                    librariesForCollections = libraries.filter { $0.id == scopedLibraryId }
                } else {
                    librariesForCollections = libraries
                }
                var collected: [ServerCollectionOption] = []
                var libraryErrors = 0
                var firstLibraryError: Error?
                await withTaskGroup(of: Result<[ServerCollectionOption], Error>.self) { group in
                    for library in librariesForCollections {
                        group.addTask { [api] in
                            do {
                                let response = try await api.libraryCollections(libraryId: library.id)
                                // Preserve `isUserCollection` so household-shared personal
                                // collections surfaced inside a library's `user_collections`
                                // group remain addable and serialize as `user_collection_id`.
                                let mapped = response.collections.map { col in
                                    ServerCollectionOption(
                                        collectionId: col.id,
                                        title: col.name,
                                        libraryId: library.id,
                                        libraryName: library.name,
                                        itemCount: col.itemCount ?? 0,
                                        posterUrl: col.posterUrl,
                                        posterThumbhash: col.posterThumbhash,
                                        isUserCollection: col.kind == .userCollections
                                    )
                                }
                                return .success(mapped)
                            } catch {
                                return .failure(error)
                            }
                        }
                    }
                    for await batch in group {
                        switch batch {
                        case .success(let options):
                            collected.append(contentsOf: options)
                        case .failure(let error):
                            libraryErrors += 1
                            if firstLibraryError == nil {
                                firstLibraryError = error
                            }
                        }
                    }
                }
                guard !Task.isCancelled, pickerLoadGeneration == myGen, requestIdentity() == startIdentity else { return }
                let ownPersonalIds = Set(nextPersonalCollections.map(\.id))
                var seen = Set<String>()
                nextServerCollections = collected
                    .filter { option in
                        if option.isUserCollection && ownPersonalIds.contains(option.collectionId) {
                            return false
                        }
                        return seen.insert(option.id).inserted
                    }
                    .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
                if libraryErrors > 0 {
                    nextServerError = ErrorState(firstLibraryError ?? URLError(.cannotLoadFromNetwork)).message
                    allSucceeded = false
                } else {
                    nextServerError = nil
                }
            case .failure(let error):
                nextAvailableLibraries = []
                nextServerCollections = []
                nextServerError = ErrorState(error).message
                allSucceeded = false
            }

            if ResponseCache.shared.wasInvalidated(CacheKey.collections, after: startCacheToken)
                || ResponseCache.shared.wasInvalidated(CacheKey.userLibraries, after: startCacheToken) {
                if attempt < 2 {
                    continue
                }
                let retryMessage = ErrorState(URLError(.cannotLoadFromNetwork)).message
                hasLoadedPickerCatalog = false
                pickerCatalogIdentity = nil
                personalCollectionsError = retryMessage
                serverCollectionsError = retryMessage
                return
            }

            recipeCatalog = nextRecipeCatalog
            hasServerRecipeCatalog = nextHasServerRecipeCatalog
            recipeCatalogIdentity = startIdentity
            personalCollections = nextPersonalCollections
            personalCollectionsError = nextPersonalError
            availableLibraries = nextAvailableLibraries
            serverCollections = nextServerCollections
            serverCollectionsError = nextServerError
            hasLoadedPickerCatalog = allSucceeded
            pickerCatalogIdentity = allSucceeded ? startIdentity : nil
            pickerCatalogCacheToken = startCacheToken
            return
        }
    }

    // MARK: - Queries

    private static func normalizedRecipeConfig(
        _ config: [String: SettingJSONValue]?
    ) -> [String: SettingJSONValue]? {
        guard var config, !config.isEmpty else { return nil }
        if case .array(let values)? = config["filter_library_ids"] {
            let ints = values.compactMap { value -> Int? in
                if case .int(let n) = value { return n }
                return nil
            }
            if ints.count == values.count {
                let uniqueSorted = Array(Set(ints)).sorted().map { SettingJSONValue.int($0) }
                config["filter_library_ids"] = .array(uniqueSorted)
            }
        }
        return config
    }

    static func matchesRecipe(
        _ row: APIv2ProfileSectionSetting,
        sectionType: String,
        params: [String: SettingJSONValue]
    ) -> Bool {
        guard row.sectionType.lowercased() == sectionType.lowercased() else { return false }
        let rowConfig = normalizedRecipeConfig(row.config)
        let targetConfig = normalizedRecipeConfig(params)
        return rowConfig == targetConfig
    }

    func isRecipeTypePresent(sectionType: String) -> Bool {
        rows.contains { !$0.hidden && $0.sectionType.lowercased() == sectionType.lowercased() }
    }

    func isRecipePresent(sectionType: String, params: [String: SettingJSONValue]) -> Bool {
        rows.contains { !$0.hidden && Self.matchesRecipe($0, sectionType: sectionType, params: params) }
    }

    func hasHiddenMatchingRecipe(sectionType: String, params: [String: SettingJSONValue]) -> Bool {
        rows.contains { $0.hidden && Self.matchesRecipe($0, sectionType: sectionType, params: params) }
    }

    func isCollectionPresent(collectionId: String, isUserCollection: Bool) -> Bool {
        ProfileHomeLayout.pinnedCollectionRow(
            collectionId: collectionId,
            isUserCollection: isUserCollection,
            in: rows
        ) != nil
    }

    // MARK: - Mutations

    /// Reorders only the visible slots inside `list`, keeping every hidden row
    /// anchored at its original index so admin order is never perturbed.
    static func reorderVisibleSlots(
        in list: [APIv2ProfileSectionSetting],
        transform: (inout [APIv2ProfileSectionSetting]) -> Bool
    ) -> [APIv2ProfileSectionSetting]? {
        let visibleIndices = list.indices.filter { !list[$0].hidden }
        var visible = visibleIndices.map { list[$0] }
        let before = visible
        guard transform(&visible), visible != before else { return nil }
        var result = list
        for (slot, row) in zip(visibleIndices, visible) {
            result[slot] = row
        }
        return result
    }

    /// Reorders visible rows using List `.onMove` offsets while keeping hidden
    /// rows anchored in their original slots.
    @discardableResult
    func moveVisible(fromOffsets source: IndexSet, toOffset destination: Int) -> Task<Void, Never> {
        let visible = visibleRows
        guard !source.isEmpty, source.allSatisfy(visible.indices.contains),
              (0...visible.count).contains(destination) else { return Task {} }
        if source.count == 1, let from = source.first {
            // A native drag moves one row. Queue the row and its target so
            // replay can't restore the order of a preceding rejected move.
            let target = destination > from ? destination - 1 : destination
            return moveVisible(id: visible[from].id, by: target - from)
        }
        let orderedIds = {
            var reordered = visible
            reordered.move(fromOffsets: source, toOffset: destination)
            return reordered.map(\.id)
        }()
        return applyEdit { rows in
            let next = Self.applyingVisibleOrder(orderedIds, to: rows)
            return next == rows ? nil : next
        }
    }

    /// Slides a visible row by `offset` (e.g. -1 up, +1 down) within visible slots,
    /// capturing the intended neighbor row so a replay after an earlier rejected
    /// save never substitutes a different neighbor at the same offset.
    @discardableResult
    func moveVisible(id: String, by offset: Int) -> Task<Void, Never> {
        let visible = visibleRows
        guard offset != 0, let index = visible.firstIndex(where: { $0.id == id }),
              visible.indices.contains(index + offset) else { return Task {} }
        let targetId = visible[index + offset].id
        let movingDown = offset > 0
        return applyEdit { rows in
            Self.reorderVisibleSlots(in: rows, transform: { currentVisible in
                guard let fromIndex = currentVisible.firstIndex(where: { $0.id == id }),
                      let targetIndex = currentVisible.firstIndex(where: { $0.id == targetId }) else { return false }
                if movingDown {
                    guard fromIndex < targetIndex else { return false }
                    let row = currentVisible.remove(at: fromIndex)
                    currentVisible.insert(row, at: targetIndex)
                } else {
                    guard fromIndex > targetIndex else { return false }
                    let row = currentVisible.remove(at: fromIndex)
                    currentVisible.insert(row, at: targetIndex)
                }
                return true
            })
        }
    }

    /// Projects a dragged visible-row ID order onto `base` without altering
    /// visibility, membership, hidden-row slots, or rows restored after drag began.
    static func applyingVisibleOrder(
        _ orderedVisibleIds: [String],
        to base: [APIv2ProfileSectionSetting]
    ) -> [APIv2ProfileSectionSetting] {
        let draftSet = Set(orderedVisibleIds)
        // Reorder only the visible slots currently occupied by IDs in the draft
        // so rows restored since the drag started (e.g. a reverted hide) stay
        // anchored at their current indices.
        let targetSlots = base.indices.filter { !base[$0].hidden && draftSet.contains(base[$0].id) }
        let byId = Dictionary(uniqueKeysWithValues: targetSlots.map { (base[$0].id, base[$0]) })
        var placed = Set<String>()
        var reordered: [APIv2ProfileSectionSetting] = []
        reordered.reserveCapacity(targetSlots.count)
        for id in orderedVisibleIds {
            if let row = byId[id], placed.insert(id).inserted {
                reordered.append(row)
            }
        }
        var result = base
        for (slot, row) in zip(targetSlots, reordered) {
            result[slot] = row
        }
        return result
    }

    private static func applyingDragPlacement(
        _ placement: DragPlacement,
        to base: [APIv2ProfileSectionSetting]
    ) -> [APIv2ProfileSectionSetting] {
        reorderVisibleSlots(in: base) { currentVisible in
            guard let fromIndex = currentVisible.firstIndex(where: { $0.id == placement.movedId }) else {
                return false
            }
            let row = currentVisible.remove(at: fromIndex)
            func insertUsingSurvivingCrossing(into visible: inout [APIv2ProfileSectionSetting]) -> Bool {
                for crossing in placement.crossings.reversed() {
                    if let neighborIdx = visible.firstIndex(where: { $0.id == crossing.neighborId }) {
                        visible.insert(row, at: crossing.movedUp ? neighborIdx : neighborIdx + 1)
                        return true
                    }
                }
                return false
            }
            if placement.preferBeforeAnchor {
                if let anchorBeforeId = placement.anchorBeforeId,
                   let beforeIndex = currentVisible.firstIndex(where: { $0.id == anchorBeforeId }) {
                    currentVisible.insert(row, at: beforeIndex + 1)
                } else if !insertUsingSurvivingCrossing(into: &currentVisible) {
                    if let anchorAfterId = placement.anchorAfterId,
                       let afterIndex = currentVisible.firstIndex(where: { $0.id == anchorAfterId }) {
                        currentVisible.insert(row, at: afterIndex)
                    } else {
                        currentVisible.insert(row, at: min(placement.fallbackIndex, currentVisible.count))
                    }
                }
            } else {
                if let anchorAfterId = placement.anchorAfterId,
                   let afterIndex = currentVisible.firstIndex(where: { $0.id == anchorAfterId }) {
                    currentVisible.insert(row, at: afterIndex)
                } else if !insertUsingSurvivingCrossing(into: &currentVisible) {
                    if let anchorBeforeId = placement.anchorBeforeId,
                       let beforeIndex = currentVisible.firstIndex(where: { $0.id == anchorBeforeId }) {
                        currentVisible.insert(row, at: beforeIndex + 1)
                    } else {
                        currentVisible.insert(row, at: min(placement.fallbackIndex, currentVisible.count))
                    }
                }
            }
            return true
        } ?? base
    }

    /// Reorders visible rows inside a separate drag draft so sibling cards
    /// spring-swap at 120Hz without firing a save per crossed slot or leaking
    /// uncommitted order into queued saves. Call `commitDraggedOrder()` on drop
    /// or `cancelDraggedOrder()` on cancellation.
    @discardableResult
    func swapVisibleDuringDrag(id: String, by offset: Int) -> Bool {
        guard phase == .loaded, !isResetting else { return false }
        var visible = visibleRows
        guard let index = visible.firstIndex(where: { $0.id == id }),
              visible.indices.contains(index + offset) else { return false }
        let crossedId = visible[index + offset].id
        let movedUp = offset < 0
        visible.swapAt(index, index + offset)
        let newIndex = index + offset

        let targetVisibleIds = visible.map(\.id)
        let baseVisibleIds = committedRows.filter { !$0.hidden }.map(\.id)
        var crossings = activeDragPlacement?.movedId == id ? (activeDragPlacement?.crossings ?? []) : []
        if let last = crossings.last, last.neighborId == crossedId && last.movedUp != movedUp {
            var reduced = crossings
            reduced.removeLast()
            let reducedPlacement: DragPlacement?
            if let prev = reduced.last {
                let prevAnchorAfter = prev.movedUp
                    ? prev.neighborId
                    : (newIndex + 1 < visible.count ? visible[newIndex + 1].id : nil)
                let prevAnchorBefore = prev.movedUp
                    ? (newIndex > 0 ? visible[newIndex - 1].id : nil)
                    : prev.neighborId
                reducedPlacement = DragPlacement(
                    movedId: id,
                    crossings: reduced,
                    anchorAfterId: prevAnchorAfter,
                    anchorBeforeId: prevAnchorBefore,
                    preferBeforeAnchor: !prev.movedUp,
                    fallbackIndex: newIndex
                )
            } else {
                reducedPlacement = nil
            }
            let replayedVisibleIds = (reducedPlacement.map { Self.applyingDragPlacement($0, to: committedRows) } ?? committedRows)
                .filter { !$0.hidden }
                .map(\.id)
            if replayedVisibleIds == targetVisibleIds {
                crossings = reduced
            } else if targetVisibleIds == baseVisibleIds {
                crossings = []
            } else {
                crossings.append(DragCrossing(neighborId: crossedId, movedUp: movedUp))
            }
        } else {
            crossings.append(DragCrossing(neighborId: crossedId, movedUp: movedUp))
        }

        dragGeneration += 1
        guard let lastCrossing = crossings.last else {
            activeDragPlacement = nil
            return true
        }
        let anchorAfterId = lastCrossing.movedUp
            ? lastCrossing.neighborId
            : (newIndex + 1 < visible.count ? visible[newIndex + 1].id : nil)
        let anchorBeforeId = lastCrossing.movedUp
            ? (newIndex > 0 ? visible[newIndex - 1].id : nil)
            : lastCrossing.neighborId
        activeDragPlacement = DragPlacement(
            movedId: id,
            crossings: crossings,
            anchorAfterId: anchorAfterId,
            anchorBeforeId: anchorBeforeId,
            preferBeforeAnchor: !lastCrossing.movedUp,
            fallbackIndex: newIndex
        )
        return true
    }

    /// Discards an active drag/grab draft without persisting it.
    func cancelDraggedOrder() {
        activeDragPlacement = nil
    }

    /// Persists the final placement of the dragged row after a live drag or tvOS
    /// grab ends (no-op if unchanged). Uses the exact same single-row placement
    /// rule as the live drag preview.
    @discardableResult
    func commitDraggedOrder() -> Task<Void, Never> {
        guard let placement = activeDragPlacement else { return Task {} }
        activeDragPlacement = nil
        return applyEdit { rows in
            let next = Self.applyingDragPlacement(placement, to: rows)
            return next == rows ? nil : next
        }
    }

    /// Moves any row to the top of the visible stack (keeping hidden rows anchored
    /// when the target is already visible, or unhiding and inserting at the top if hidden).
    @discardableResult
    func moveToTop(id: String) -> Task<Void, Never> {
        applyEdit { rows in
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return nil }
            if !rows[index].hidden {
                return Self.reorderVisibleSlots(in: rows, transform: { visible in
                    guard let visibleIndex = visible.firstIndex(where: { $0.id == id }),
                          visibleIndex > 0 else { return false }
                    let row = visible.remove(at: visibleIndex)
                    visible.insert(row, at: 0)
                    return true
                })
            }
            var next = rows
            var row = next.remove(at: index)
            row.hidden = false
            next.insert(row, at: 0)
            return next
        }
    }

    /// Moves a visible row to the bottom of the visible slots without moving hidden rows.
    @discardableResult
    func moveToBottom(id: String) -> Task<Void, Never> {
        applyEdit { rows in
            Self.reorderVisibleSlots(in: rows, transform: { visible in
                guard let index = visible.firstIndex(where: { $0.id == id }),
                      index < visible.count - 1 else { return false }
                let row = visible.remove(at: index)
                visible.append(row)
                return true
            })
        }
    }

    @discardableResult
    func setHidden(_ hidden: Bool, id: String) -> Task<Void, Never> {
        applyEdit { rows in
            guard let index = rows.firstIndex(where: { $0.id == id }),
                  rows[index].hidden != hidden else { return nil }
            var next = rows
            next[index].hidden = hidden
            return next
        }
    }

    @discardableResult
    func addRecipeRow(
        sectionType: String,
        title: String,
        config: [String: SettingJSONValue]? = nil,
        itemLimit: Int = 20,
        featured: Bool = false
    ) -> Task<Void, Never> {
        let nonEmptyConfig = (config?.isEmpty == false) ? config : nil
        let matchesRequestedRecipe: (APIv2ProfileSectionSetting) -> Bool = { row in
            Self.matchesRecipe(row, sectionType: sectionType, params: nonEmptyConfig ?? [:])
                && row.displayTitle.caseInsensitiveCompare(title) == .orderedSame
                && row.itemLimit == itemLimit
                && row.featured == featured
        }
        // Capture any currently matching hidden row to prefer on replay; keep
        // the full Add intent so if an optimistic match rolls back or mutates,
        // rebasing rechecks it and falls back to normal lookup/creation.
        let preferredId: String? = (!featured && itemLimit == 20)
            ? committedRows.first(where: { $0.hidden && matchesRequestedRecipe($0) })?.id
            : nil
        let id = newID()
        return applyEdit { rows in
            if let preferredId,
               let existingIdx = rows.firstIndex(where: { $0.id == preferredId }),
               matchesRequestedRecipe(rows[existingIdx]) {
                guard rows[existingIdx].hidden else { return nil }
                var next = rows
                next[existingIdx].hidden = false
                return next
            }
            if !featured && itemLimit == 20,
               let existingIdx = rows.firstIndex(where: { $0.hidden && matchesRequestedRecipe($0) }) {
                var next = rows
                next[existingIdx].hidden = false
                return next
            }
            guard !rows.contains(where: { $0.id == id }) else { return nil }
            let newRow = APIv2ProfileSectionSetting(
                id: id,
                sectionType: sectionType,
                title: title,
                defaultTitle: title,
                featured: featured,
                itemLimit: itemLimit,
                hidden: false,
                isCustom: true,
                customized: true,
                position: ProfileHomeLayout.nextAppendPosition(after: rows),
                config: nonEmptyConfig
            )
            var next = rows
            next.append(newRow)
            return next
        }
    }

    @discardableResult
    func addCollectionRow(
        collectionId: String,
        title: String,
        isUserCollection: Bool,
        itemLimit: Int = 20,
        featured: Bool = false
    ) -> Task<Void, Never> {
        let matchesRequestedCollection: (APIv2ProfileSectionSetting) -> Bool = { row in
            ProfileHomeLayout.matchingCollectionRow(
                collectionId: collectionId,
                isUserCollection: isUserCollection,
                in: [row]
            ) != nil
                && row.displayTitle.caseInsensitiveCompare(title) == .orderedSame
                && row.itemLimit == itemLimit
                && row.featured == featured
        }
        let preferredId: String? = {
            guard !featured && itemLimit == 20,
                  let existing = committedRows.first(where: { $0.hidden && matchesRequestedCollection($0) }) else {
                return nil
            }
            return existing.id
        }()
        let id = newID()
        return applyEdit { rows in
            if let preferredId,
               let existingIdx = rows.firstIndex(where: { $0.id == preferredId }),
               matchesRequestedCollection(rows[existingIdx]) {
                guard rows[existingIdx].hidden else { return nil }
                var next = rows
                next[existingIdx].hidden = false
                return next
            }
            if !featured && itemLimit == 20,
               let existingIdx = rows.firstIndex(where: { $0.hidden && matchesRequestedCollection($0) }) {
                var next = rows
                next[existingIdx].hidden = false
                return next
            }
            guard !rows.contains(where: { $0.id == id }) else { return nil }
            let newRow = ProfileHomeLayout.makeCollectionRow(
                id: id,
                title: title,
                collectionId: collectionId,
                isUserCollection: isUserCollection,
                position: ProfileHomeLayout.nextAppendPosition(after: rows),
                itemLimit: itemLimit,
                featured: featured
            )
            var next = rows
            next.append(newRow)
            return next
        }
    }

    @discardableResult
    func addCollectionPostersRow(
        title: String,
        refs: [(isUserCollection: Bool, id: String)]
    ) -> Task<Void, Never> {
        guard !refs.isEmpty else { return Task {} }
        let entries: [SettingJSONValue] = refs.map { ref in
            let key = ref.isUserCollection ? "user_collection_id" : "library_collection_id"
            return .object([key: .string(ref.id)])
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmed.isEmpty
            ? AppLanguage.string(.collectionsTitle)
            : trimmed
        let id = newID()
        return applyEdit { rows in
            guard !rows.contains(where: { $0.id == id }) else { return nil }
            let newRow = APIv2ProfileSectionSetting(
                id: id,
                sectionType: "collection_posters",
                title: effectiveTitle,
                defaultTitle: effectiveTitle,
                featured: false,
                itemLimit: 20,
                hidden: false,
                isCustom: true,
                customized: true,
                position: ProfileHomeLayout.nextAppendPosition(after: rows),
                config: ["collections": .array(entries)]
            )
            var next = rows
            next.append(newRow)
            return next
        }
    }

    @discardableResult
    func removeCustomRow(id: String) -> Task<Void, Never> {
        applyEdit { rows in
            guard let index = rows.firstIndex(where: { $0.id == id && $0.isCustom }) else { return nil }
            var next = rows
            next.remove(at: index)
            return next
        }
    }

    struct QuickActionResult: Equatable, Sendable {
        let succeeded: Bool
        let errorMessage: String?
    }

    /// Serializes a Home feed quick action's fresh layout read, mutation, and save
    /// so two rapid context-menu actions never supersede each other's read, and
    /// aborts if the active profile/server changes before the mutation runs.
    func performQuickAction(
        _ mutation: @escaping @MainActor (HomeSectionsEditorModel) -> Task<Void, Never>
    ) async -> QuickActionResult {
        let requestedIdentity = requestIdentity()
        quickActionGeneration += 1
        let previous = quickActionChain
        let task = Task<QuickActionResult, Never> { @MainActor in
            await previous?.value
            guard !Task.isCancelled, self.requestIdentity() == requestedIdentity else {
                return QuickActionResult(succeeded: false, errorMessage: nil)
            }
            let loaded = await self.loadUnlocked()
            guard !Task.isCancelled,
                  loaded,
                  self.phase == .loaded,
                  self.requestIdentity() == requestedIdentity else {
                let message: String? = if self.requestIdentity() == requestedIdentity, !Task.isCancelled {
                    self.saveError ?? ErrorState(URLError(.cannotLoadFromNetwork)).message
                } else {
                    nil
                }
                return QuickActionResult(succeeded: false, errorMessage: message)
            }
            let startFailureCount = self.saveFailureCount
            await mutation(self).value
            var gen: Int
            repeat {
                gen = self.editGeneration
                await self.saveChain?.value
            } while gen != self.editGeneration || self.pendingSaveCount > 0
            guard self.requestIdentity() == requestedIdentity else {
                return QuickActionResult(succeeded: false, errorMessage: nil)
            }
            let failed = self.saveFailureCount > startFailureCount
            let message = failed ? self.saveError : nil
            // Home shows this failure in an alert, so the editor must not
            // show it again the next time it opens.
            if failed { self.acknowledgedFailureCount = self.saveFailureCount }
            return QuickActionResult(succeeded: !failed, errorMessage: message)
        }
        quickActionChain = Task { _ = await task.value }
        return await task.value
    }

    /// Waits for any queued row saves to settle before closing Customize Mode.
    /// Returns `false` if any unacknowledged save failed (either right before
    /// Done or during the waited batch, even if a later save succeeded) so the
    /// editor stays open once to show the failure; a subsequent Done tap with no
    /// new failure acknowledges it and closes cleanly. Pass `acknowledgesFailure:
    /// false` for an editor that isn't on screen, so its error is still there
    /// when it is shown.
    func waitForPendingSaves(acknowledgesFailure: Bool = true) async -> Bool {
        // Home reports the failures of its own quick actions.
        await quickActionChain?.value
        // Edits made before a failed reload are still unsent. Loading the
        // layout again saves them.
        if phase != .loaded, !pendingEdits.isEmpty { await load() }
        let failureCountAtTap = saveFailureCount
        var generation: Int
        repeat {
            generation = editGeneration
            await saveChain?.value
        } while generation != editGeneration || pendingSaveCount > 0
        if saveFailureCount > acknowledgedFailureCount || saveFailureCount > failureCountAtTap {
            if acknowledgesFailure { acknowledgedFailureCount = saveFailureCount }
            return false
        }
        return true
    }

    func resetToServerDefault() async {
        guard let auth, !isResetting, !isRefreshing, phase == .loaded else { return }
        let startIdentity = requestIdentity()
        isResetting = true
        activeDragPlacement = nil
        // Invalidate concurrent reads without bumping `editGeneration`, so a
        // prior queued PUT that fails can still restore `confirmedRows` if DELETE
        // also fails.
        loadGeneration += 1
        let previous = saveChain
        let task = Task { @MainActor in
            await previous?.value
            defer { self.isResetting = false }
            guard !Task.isCancelled, self.requestIdentity() == startIdentity else { return }
            do {
                try await self.api.resetProfileLayout(scope: self.scope, auth: auth)
                guard !Task.isCancelled, self.requestIdentity() == startIdentity else { return }
                // Invalidate pre-reset state immediately once the server accepts DELETE
                // so a failed reload can never resend pre-reset overrides.
                self.editGeneration += 1
                self.auth = nil
                self.saved = []
                self.confirmedRows = []
                self.committedRows = []
                self.pendingEdits.removeAll()
                self.pendingEditsIdentity = nil
                self.activeDragPlacement = nil
                self.hasLoadedFromServer = false
                self.phase = .loading
                self.saveError = nil
                self.acknowledgedFailureCount = self.saveFailureCount
                Self.refreshScope(self.scope)
                await self.reloadAfterReset(expectedIdentity: startIdentity, preservingError: nil)
            } catch {
                guard self.requestIdentity() == startIdentity else { return }
                let message = ErrorState(error).message
                let mayHaveApplied = APIv2MutationOutcome(error).mayHaveApplied
                // When DELETE may have reached the server, clear pre-reset pending
                // edits so a subsequent edit cannot re-upload stale overrides. On a
                // definite rejection, retain unsent intents so reloadAfterReset
                // rebases them onto the fresh layout and saves them afterward.
                self.editGeneration += 1
                self.auth = nil
                self.saved = []
                self.confirmedRows = []
                self.committedRows = []
                if mayHaveApplied {
                    self.pendingEdits.removeAll()
                    self.pendingEditsIdentity = nil
                }
                self.activeDragPlacement = nil
                self.hasLoadedFromServer = false
                self.phase = .loading
                self.saveError = message
                // Count it like a failed save, so a replayed edit can't clear it unseen.
                self.saveFailureCount += 1
                Self.refreshScope(self.scope)
                await self.reloadAfterReset(expectedIdentity: startIdentity, preservingError: message)
                if !mayHaveApplied,
                   self.phase == .loaded,
                   self.pendingEditsIdentity == startIdentity,
                   !self.pendingEdits.isEmpty {
                    if self.committedRows != self.confirmedRows {
                        await self.saveCurrentRows()
                    } else {
                        // The reloaded layout already has these edits; settle them
                        // so a later load can't replay them over another change.
                        self.pendingEdits.removeAll()
                        self.pendingEditsIdentity = nil
                    }
                }
            }
        }
        saveChain = task
        await task.value
    }

    private func reloadAfterReset(expectedIdentity: HTTPRequestIdentity?, preservingError: String?) async {
        loadGeneration += 1
        let myLoadGen = loadGeneration
        let startDragGen = dragGeneration
        isRefreshing = true
        defer {
            if loadGeneration == myLoadGen {
                isRefreshing = false
            }
        }
        for attempt in 0..<3 {
            let startCacheToken = ResponseCache.shared.writeToken
            do {
                let layout = try await api.profileLayout(scope: scope)
                guard !Task.isCancelled, loadGeneration == myLoadGen, requestIdentity() == expectedIdentity else { return }
                if ResponseCache.shared.wasInvalidated(scopeCacheKey, after: startCacheToken) {
                    if attempt < 2 {
                        continue
                    }
                    let message = preservingError ?? ErrorState(URLError(.cannotLoadFromNetwork)).message
                    if dragGeneration == startDragGen {
                        activeDragPlacement = nil
                    }
                    phase = .failed(message)
                    saveError = message
                    return
                }
                auth = layout.auth
                saved = layout.saved
                confirmedRows = layout.rows
                if pendingEditsIdentity == expectedIdentity, !pendingEdits.isEmpty {
                    committedRows = Self.reapply(pendingEdits, to: layout.rows)
                } else {
                    pendingEdits.removeAll()
                    pendingEditsIdentity = nil
                    committedRows = layout.rows
                }
                if let placement = activeDragPlacement,
                   !committedRows.contains(where: { $0.id == placement.movedId && !$0.hidden }) {
                    activeDragPlacement = nil
                }
                hasLoadedFromServer = true
                saveError = preservingError
                phase = .loaded
                return
            } catch {
                guard !(error is CancellationError),
                      !Task.isCancelled,
                      loadGeneration == myLoadGen,
                      requestIdentity() == expectedIdentity else { return }
                let message = preservingError ?? ErrorState(error).message
                if dragGeneration == startDragGen {
                    activeDragPlacement = nil
                }
                phase = .failed(message)
                saveError = message
                return
            }
        }
    }

    /// Re-fetches Home or Library feeds immediately.
    func triggerFeedRefresh() {
        Self.refreshScope(scope)
    }

    // MARK: - Persistence

    private static func reapply(
        _ edits: [PendingEdit],
        to base: [APIv2ProfileSectionSetting]
    ) -> [APIv2ProfileSectionSetting] {
        edits.reduce(base) { current, edit in
            edit.applyTo(current) ?? current
        }
    }

    private func applyEdit(
        _ transform: @escaping ([APIv2ProfileSectionSetting]) -> [APIv2ProfileSectionSetting]?
    ) -> Task<Void, Never> {
        guard phase == .loaded, !isResetting,
              let next = transform(committedRows),
              next != committedRows else { return Task {} }
        activeDragPlacement = nil
        committedRows = next
        if pendingSaveCount == 0 {
            saveError = nil
            acknowledgedFailureCount = saveFailureCount
        }
        editGeneration += 1
        let gen = editGeneration
        let identity = requestIdentity()
        if pendingEditsIdentity != identity {
            pendingEdits.removeAll()
            pendingEditsIdentity = identity
        }
        pendingEdits.append(PendingEdit(generation: gen, applyTo: transform))
        pendingSaveCount += 1
        let previous = saveChain
        let task = Task { @MainActor in
            defer { self.pendingSaveCount = max(0, self.pendingSaveCount - 1) }
            await previous?.value
            await self.saveCurrentRows()
        }
        saveChain = task
        return task
    }

    private func saveCurrentRows() async {
        guard phase == .loaded, hasLoadedFromServer, let auth else { return }
        guard committedRows != confirmedRows else {
            pendingEdits.removeAll { $0.generation <= editGeneration }
            if pendingEdits.isEmpty { pendingEditsIdentity = nil }
            return
        }
        let startIdentity = requestIdentity()
        let sent = committedRows
        let sentGeneration = editGeneration
        let overrides = ProfileHomeLayout.overrides(
            rows: sent,
            baseline: confirmedRows,
            saved: saved,
            newID: newID
        )
        isSaving = true
        defer { isSaving = false }
        do {
            try await api.saveProfileLayout(overrides, scope: scope, auth: auth)
            guard requestIdentity() == startIdentity else { return }
            saved = overrides
            confirmedRows = sent
            pendingEdits.removeAll { $0.generation <= sentGeneration }
            if pendingEdits.isEmpty { pendingEditsIdentity = nil }
            if saveFailureCount == acknowledgedFailureCount {
                saveError = nil
            }
            Self.refreshScope(scope)
        } catch {
            guard requestIdentity() == startIdentity else { return }
            let message = ErrorState(error).message
            saveFailureCount += 1
            pendingEdits.removeAll { $0.generation <= sentGeneration }
            if pendingEdits.isEmpty { pendingEditsIdentity = nil }
            if APIv2MutationOutcome(error).mayHaveApplied {
                // PUT may have committed on the server before the response was
                // lost; clear the stale baseline and reconcile from the server
                // without invalidating or discarding newer queued edits. Any
                // edits newer than `sentGeneration` stay in `pendingEdits`, get
                // rebased over the authoritative reload, and are sent by the
                // next queued save in `saveChain`.
                self.auth = nil
                saved = []
                confirmedRows = []
                if pendingEdits.isEmpty {
                    committedRows = []
                }
                hasLoadedFromServer = false
                phase = .loading
                saveError = message
                Self.refreshScope(scope)
                await reloadAfterReset(expectedIdentity: startIdentity, preservingError: message)
            } else {
                // Definite rejection: restore confirmedRows (or rebase newer
                // queued edits onto confirmedRows) without clobbering an active
                // drag draft.
                if editGeneration == sentGeneration {
                    committedRows = confirmedRows
                } else {
                    committedRows = Self.reapply(pendingEdits, to: confirmedRows)
                }
                saveError = message
            }
        }
    }

    enum RefreshNotificationKey {
        static let libraryId = "libraryId"
        static let collectionId = "collectionId"
    }

    static func refreshScope(_ scope: ProfileSectionsScope) {
        StartupContentPrefetcher.invalidateHomeSectionsInFlight()
        ResponseCache.shared.remove(CacheKey.homeSections)
        var userInfo: [AnyHashable: Any]? = nil
        if case .library(let libraryId) = scope {
            StartupContentPrefetcher.invalidateLibrarySectionsInFlight(libraryId: libraryId)
            ResponseCache.shared.removeAll(withPrefix: CacheKey.librarySections(libraryId))
            userInfo = [RefreshNotificationKey.libraryId: libraryId]
        }
        NotificationCenter.default.post(name: .homeSectionsShouldRefresh, object: nil, userInfo: userInfo)
    }

    private struct DeferredCollectionRefresh {
        let identity: HTTPRequestIdentity?
        var postCollectionItemsChange: Bool
    }

    private static var collectionMembershipBatchDepth = 0
    private static var deferredCollectionMembershipRefresh: [String: DeferredCollectionRefresh] = [:]

    /// Defers feed and collection-detail refresh notifications while a
    /// card-owned collection editor sheet is presented so removing a title from
    /// the currently displayed row does not unmount the card and dismiss the
    /// sheet before the user finishes. Caches are still invalidated immediately.
    static func beginCollectionMembershipBatch() {
        collectionMembershipBatchDepth += 1
    }

    static func endCollectionMembershipBatch() {
        collectionMembershipBatchDepth = max(0, collectionMembershipBatchDepth - 1)
        guard collectionMembershipBatchDepth == 0, !deferredCollectionMembershipRefresh.isEmpty else { return }
        let pending = deferredCollectionMembershipRefresh
        deferredCollectionMembershipRefresh.removeAll()
        let currentIdentity = HTTPRequestIdentity.activeProfile()
        for (collectionId, entry) in pending {
            guard entry.identity == currentIdentity else { continue }
            postCollectionRefresh(collectionId, itemsChanged: entry.postCollectionItemsChange)
        }
    }

    /// Invalidates Home and all Library section reads/caches when collection
    /// membership changes and notifies mounted feeds (which coalesce or defer
    /// reloads when off-screen, or until an active collection sheet closes).
    static func refreshCollectionMembership(collectionId: String, postCollectionItemsChange: Bool = false) {
        StartupContentPrefetcher.invalidateHomeSectionsInFlight()
        StartupContentPrefetcher.invalidateAllLibrarySectionsInFlight()
        ResponseCache.shared.remove(CacheKey.homeSections)
        ResponseCache.shared.removeAll(withPrefix: "library:")
        if collectionMembershipBatchDepth > 0 {
            let currentIdentity = HTTPRequestIdentity.activeProfile()
            if var existing = deferredCollectionMembershipRefresh[collectionId],
               existing.identity == currentIdentity {
                existing.postCollectionItemsChange = existing.postCollectionItemsChange || postCollectionItemsChange
                deferredCollectionMembershipRefresh[collectionId] = existing
            } else {
                deferredCollectionMembershipRefresh[collectionId] = DeferredCollectionRefresh(
                    identity: currentIdentity,
                    postCollectionItemsChange: postCollectionItemsChange
                )
            }
            return
        }
        postCollectionRefresh(collectionId, itemsChanged: postCollectionItemsChange)
    }

    private static func postCollectionRefresh(_ collectionId: String, itemsChanged: Bool) {
        NotificationCenter.default.post(
            name: .homeSectionsShouldRefresh,
            object: nil,
            userInfo: [RefreshNotificationKey.collectionId: collectionId]
        )
        if itemsChanged {
            NotificationCenter.default.post(name: .collectionItemsDidChange, object: collectionId)
        }
    }
}

// MARK: - Home Preferences Model

/// Reads and updates the profile's Home display preferences:
/// `ui.next_up_mode`, `ui.next_up_new_releases_first`, `ui.next_up_rewatch`,
/// and `home.hide_watched_items`.
@Observable
@MainActor
final class HomePreferencesModel {
    enum NextUpMode: String, CaseIterable, Identifiable, Sendable {
        case combined
        case separate

        var id: String { rawValue }

        var titleResource: LocalizedStringResource {
            switch self {
            case .combined: .settingsManifestUiNextUpModeOptionCombined
            case .separate: .homeCustomizeNextUpSeparate
            }
        }

        var title: String {
            AppLanguage.string(titleResource)
        }

        var subtitleResource: LocalizedStringResource {
            switch self {
            case .combined: .homeCustomizeNextUpCombinedSubtitle
            case .separate: .homeCustomizeNextUpSeparateSubtitle
            }
        }

        var subtitle: String {
            AppLanguage.string(subtitleResource)
        }
    }

    enum PreferenceKey: Hashable, Sendable {
        case standard(SettingKey)
        case uiNextUpRewatch

        static let uiNextUpMode = Self.standard(.uiNextUpMode)
        static let uiNextUpNewReleasesFirst = Self.standard(.uiNextUpNewReleasesFirst)
        static let homeHideWatchedItems = Self.standard(.homeHideWatchedItems)

        var rawValue: String {
            switch self {
            case .standard(let key): key.rawValue
            case .uiNextUpRewatch: NextUpRewatch.key
            }
        }
    }

    var nextUpMode: NextUpMode = .combined
    var newReleasesFirst = false
    var rewatchNextUp = false
    var hideWatchedItems = false
    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var queuedWriteCount = 0
    private(set) var recoveryLoadCount = 0
    private(set) var errorMessage: String?

    var hasPendingWrites: Bool { queuedWriteCount > 0 || recoveryLoadCount > 0 }
    /// True only after both the contract capability probe and the effective-values
    /// read succeeded for the current server and profile.
    private struct KeyScope: Hashable {
        let identity: HTTPRequestIdentity
        let key: PreferenceKey

        func hash(into hasher: inout Hasher) {
            hasher.combine(identity.serverId)
            hasher.combine(identity.serverURL)
            hasher.combine(identity.profileId)
            hasher.combine(identity.clientFamily)
            hasher.combine(identity.localAccountId)
            hasher.combine(key)
        }
    }

    private(set) var isAuthorized = false
    private(set) var supportedKeys = Set<PreferenceKey>()
    private var reconcilingKeys = Set<KeyScope>()

    private struct DeferredWrite {
        let generation: Int
        let value: SettingJSONValue
    }

    @ObservationIgnored private let transport: HomePreferencesTransport
    @ObservationIgnored private let writer: ProfileSettingsWriter
    @ObservationIgnored private let requestIdentity: @MainActor () -> HTTPRequestIdentity?
    private var loadedIdentity: HTTPRequestIdentity?
    @ObservationIgnored private var loadSequence = 0
    @ObservationIgnored private var confirmedNextUpMode: NextUpMode = .combined
    @ObservationIgnored private var confirmedNewReleasesFirst = false
    @ObservationIgnored private var confirmedRewatchNextUp = false
    @ObservationIgnored private var confirmedHideWatchedItems = false
    @ObservationIgnored private var keyGeneration: [KeyScope: Int] = [:]
    @ObservationIgnored private var pendingWrites: [KeyScope: Int] = [:]
    @ObservationIgnored private var settledWrites: [KeyScope: Int] = [:]
    @ObservationIgnored private var uncertainConfirmedKeys = Set<KeyScope>()
    @ObservationIgnored private var deferredWrites: [KeyScope: DeferredWrite] = [:]
    @ObservationIgnored private var keyWriteTail: [KeyScope: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeWriteCount = 0
    @ObservationIgnored private var activeLoadCount = 0
    @ObservationIgnored private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var writeFailureCount = 0
    @ObservationIgnored private var acknowledgedFailureCount = 0

    private static let preferenceKeys: [PreferenceKey] = [
        .uiNextUpMode,
        .uiNextUpNewReleasesFirst,
        .uiNextUpRewatch,
        .homeHideWatchedItems,
    ]

    init(
        transport: HomePreferencesTransport = SiloSettingTransport(),
        writer: ProfileSettingsWriter = ProfileSettingsWriter(),
        requestIdentity: @escaping @MainActor () -> HTTPRequestIdentity? = HTTPRequestIdentity.activeProfile
    ) {
        self.transport = transport
        self.writer = writer
        self.requestIdentity = requestIdentity
    }

    var hasReconcilingKeys: Bool {
        guard let identity = requestIdentity() else { return false }
        return reconcilingKeys.contains { $0.identity == identity }
    }

    func canEdit(_ key: PreferenceKey) -> Bool {
        guard let identity = loadedIdentity, identity == requestIdentity() else { return false }
        return isAuthorized
            && supportedKeys.contains(key)
            && !reconcilingKeys.contains(KeyScope(identity: identity, key: key))
    }

    private func isAuthorizedForWrite(_ key: PreferenceKey, identity: HTTPRequestIdentity) -> Bool {
        isAuthorized
            && supportedKeys.contains(key)
            && loadedIdentity == identity
            && requestIdentity() == identity
            && !reconcilingKeys.contains(KeyScope(identity: identity, key: key))
    }

    func load() async {
        await load(preservingError: nil, scheduledAtFailureCount: nil)
    }

    private func load(preservingError: String?, scheduledAtFailureCount: Int?) async {
        activeLoadCount += 1
        defer {
            activeLoadCount = max(0, activeLoadCount - 1)
            resumeWriteWaitersIfIdle()
        }
        loadSequence += 1
        let sequence = loadSequence
        guard let identity = requestIdentity() else {
            isLoading = false
            isAuthorized = false
            supportedKeys = []
            loadedIdentity = nil
            errorMessage = nil
            return
        }
        if loadedIdentity != identity {
            isAuthorized = false
            supportedKeys = []
            loadedIdentity = nil
        }
        isLoading = true
        defer {
            if loadSequence == sequence {
                isLoading = false
            }
        }
        if preservingError == nil && writeFailureCount <= acknowledgedFailureCount {
            errorMessage = nil
        }

        let startWriteFailureCount = scheduledAtFailureCount ?? writeFailureCount
        let capturedGenerations = Dictionary(uniqueKeysWithValues: Self.preferenceKeys.map { key in
            let scope = KeyScope(identity: identity, key: key)
            return (key, keyGeneration[scope, default: 0])
        })
        let capturedSettled = Dictionary(uniqueKeysWithValues: Self.preferenceKeys.map { key in
            let scope = KeyScope(identity: identity, key: key)
            return (key, settledWrites[scope, default: 0])
        })
        // Discard all unavailable keys while surfacing only the first failed
        // write. Preserve an earlier error when this is a recovery read.
        func discardUnavailableWrites(
            keeping supported: Set<PreferenceKey> = [],
            failure: (PreferenceKey) -> SettingsAPIError
        ) {
            var firstDropped: PreferenceKey?
            for key in Self.preferenceKeys where !supported.contains(key) {
                let scope = KeyScope(identity: identity, key: key)
                if deferredWrites.removeValue(forKey: scope) != nil, firstDropped == nil {
                    firstDropped = key
                }
                reconcilingKeys.remove(scope)
            }
            guard let firstDropped else { return }
            writeFailureCount += 1
            if errorMessage == nil {
                errorMessage = preservingError ?? ErrorState(failure(firstDropped)).message
            }
        }

        let capabilitiesResult = await transport.contractCapabilities(requestIdentity: identity)
        guard !Task.isCancelled, loadSequence == sequence, requestIdentity() == identity else { return }

        guard case .available(let capabilities) = capabilitiesResult else {
            isAuthorized = false
            supportedKeys = []
            loadedIdentity = nil
            switch capabilitiesResult {
            case .unavailable:
                discardUnavailableWrites { .scopeNotAllowed(key: $0.rawValue, scope: .profile) }
            case .serverUpgradeRequired:
                discardUnavailableWrites { _ in .serverUpgradeRequired }
            case .failed(let err):
                if writeFailureCount == startWriteFailureCount {
                    errorMessage = preservingError ?? ErrorState(err).message
                }
                if deferredWrites.contains(where: { $0.key.identity == identity })
                    || reconcilingKeys.contains(where: { $0.identity == identity }) {
                    writeFailureCount += 1
                }
            case .available:
                break
            }
            return
        }

        let keysSupportedByContract = Self.preferenceKeys.compactMap { key -> SettingKey? in
            guard case .standard(let standard) = key, capabilities.supports(standard) else { return nil }
            return standard
        }
        guard !keysSupportedByContract.isEmpty else {
            isAuthorized = false
            supportedKeys = []
            loadedIdentity = nil
            discardUnavailableWrites { .unknownSetting(key: $0.rawValue) }
            return
        }

        do {
            let response = try await transport.effectiveValues(
                keys: keysSupportedByContract,
                requestIdentity: identity
            )
            guard !Task.isCancelled, loadSequence == sequence, requestIdentity() == identity else { return }
            let byKey = response.byKey
            var resolvedKeys = Set<PreferenceKey>()
            var deferredToDispatch: [(PreferenceKey, DeferredWrite)] = []
            var reconciledConfirmedValueChanged = false
            var reconciledRewatchChanged = false

            func isUntouched(_ key: PreferenceKey) -> Bool {
                let scope = KeyScope(identity: identity, key: key)
                return keyGeneration[scope, default: 0] == capturedGenerations[key, default: 0]
                    && settledWrites[scope, default: 0] == capturedSettled[key, default: 0]
                    && pendingWrites[scope, default: 0] == 0
            }

            if keysSupportedByContract.contains(.uiNextUpMode), response.servesAll([.uiNextUpMode]) {
                resolvedKeys.insert(.uiNextUpMode)
                if isUntouched(.uiNextUpMode) {
                    let serverVal = byKey[.uiNextUpMode]?.value.stringValue.flatMap(NextUpMode.init(rawValue:)) ?? .combined
                    let scope = KeyScope(identity: identity, key: .uiNextUpMode)
                    if (reconcilingKeys.contains(scope) || uncertainConfirmedKeys.contains(scope))
                        && confirmedNextUpMode != serverVal {
                        reconciledConfirmedValueChanged = true
                    }
                    confirmedNextUpMode = serverVal
                    uncertainConfirmedKeys.remove(scope)
                    reconcilingKeys.remove(scope)
                    if let deferred = deferredWrites.removeValue(forKey: scope),
                       deferred.generation == keyGeneration[scope] {
                        deferredToDispatch.append((.uiNextUpMode, deferred))
                    } else {
                        nextUpMode = serverVal
                    }
                }
            }
            if keysSupportedByContract.contains(.uiNextUpNewReleasesFirst), response.servesAll([.uiNextUpNewReleasesFirst]) {
                resolvedKeys.insert(.uiNextUpNewReleasesFirst)
                if isUntouched(.uiNextUpNewReleasesFirst) {
                    let serverVal = byKey[.uiNextUpNewReleasesFirst]?.value.boolValue ?? false
                    let scope = KeyScope(identity: identity, key: .uiNextUpNewReleasesFirst)
                    if (reconcilingKeys.contains(scope) || uncertainConfirmedKeys.contains(scope))
                        && confirmedNewReleasesFirst != serverVal {
                        reconciledConfirmedValueChanged = true
                    }
                    confirmedNewReleasesFirst = serverVal
                    uncertainConfirmedKeys.remove(scope)
                    reconcilingKeys.remove(scope)
                    if let deferred = deferredWrites.removeValue(forKey: scope),
                       deferred.generation == keyGeneration[scope] {
                        deferredToDispatch.append((.uiNextUpNewReleasesFirst, deferred))
                    } else {
                        newReleasesFirst = serverVal
                    }
                }
            }
            if keysSupportedByContract.contains(.homeHideWatchedItems), response.servesAll([.homeHideWatchedItems]) {
                resolvedKeys.insert(.homeHideWatchedItems)
                if isUntouched(.homeHideWatchedItems) {
                    let serverVal = byKey[.homeHideWatchedItems]?.value.boolValue ?? false
                    let scope = KeyScope(identity: identity, key: .homeHideWatchedItems)
                    if (reconcilingKeys.contains(scope) || uncertainConfirmedKeys.contains(scope))
                        && confirmedHideWatchedItems != serverVal {
                        reconciledConfirmedValueChanged = true
                    }
                    confirmedHideWatchedItems = serverVal
                    uncertainConfirmedKeys.remove(scope)
                    reconcilingKeys.remove(scope)
                    if let deferred = deferredWrites.removeValue(forKey: scope),
                       deferred.generation == keyGeneration[scope] {
                        deferredToDispatch.append((.homeHideWatchedItems, deferred))
                    } else {
                        hideWatchedItems = serverVal
                    }
                }
            }

            // On first load the standard controls can be used while the
            // optional contract is still in flight. Keep recovery atomic so
            // a cancelled lookup cannot lose a deferred edit.
            if loadedIdentity == nil, deferredToDispatch.isEmpty, !reconciledConfirmedValueChanged {
                loadedIdentity = identity
                supportedKeys = resolvedKeys
                isAuthorized = !resolvedKeys.isEmpty
            }
            // A missing definition, stale capabilities, or a failed optional
            // read must never reject the ordinary Home preferences.
            let rewatch = try? await transport.nextUpRewatch(capabilities: capabilities, identity: identity)
            guard !Task.isCancelled, loadSequence == sequence, requestIdentity() == identity else { return }
            if let serverVal = rewatch {
                resolvedKeys.insert(.uiNextUpRewatch)
                if isUntouched(.uiNextUpRewatch) {
                    let scope = KeyScope(identity: identity, key: .uiNextUpRewatch)
                    if (reconcilingKeys.contains(scope) || uncertainConfirmedKeys.contains(scope))
                        && confirmedRewatchNextUp != serverVal {
                        reconciledConfirmedValueChanged = true
                        reconciledRewatchChanged = true
                    }
                    confirmedRewatchNextUp = serverVal
                    uncertainConfirmedKeys.remove(scope)
                    reconcilingKeys.remove(scope)
                    if let deferred = deferredWrites.removeValue(forKey: scope),
                       deferred.generation == keyGeneration[scope] {
                        deferredToDispatch.append((.uiNextUpRewatch, deferred))
                    } else {
                        rewatchNextUp = serverVal
                    }
                }
            } else if isUntouched(.uiNextUpRewatch) {
                rewatchNextUp = false
                confirmedRewatchNextUp = false
            }

            discardUnavailableWrites(keeping: resolvedKeys) { .unknownSetting(key: $0.rawValue) }

            loadedIdentity = identity
            supportedKeys = resolvedKeys
            isAuthorized = !resolvedKeys.isEmpty
            if reconciledRewatchChanged {
                SessionConfiguration.shared.rewatchChanged(confirmedRewatchNextUp)
            } else if reconciledConfirmedValueChanged {
                HomeSectionsEditorModel.refreshScope(.home)
            }
            let hadNewerWriteFailure = writeFailureCount != startWriteFailureCount
            let hadUnacknowledgedWriteFailure = writeFailureCount > acknowledgedFailureCount
            if !hadNewerWriteFailure && !hadUnacknowledgedWriteFailure {
                errorMessage = preservingError
            } else if let preservingError, errorMessage == nil {
                errorMessage = preservingError
            }

            for (key, deferred) in deferredToDispatch {
                applyOptimistic(deferred.value, for: key)
                enqueueWrite(
                    key: key,
                    value: deferred.value,
                    identity: identity
                )
            }

            let needsReconciliation = resolvedKeys.contains { key in
                let scope = KeyScope(identity: identity, key: key)
                return reconcilingKeys.contains(scope) && pendingWrites[scope, default: 0] == 0
            }
            if needsReconciliation {
                scheduleRecoveryLoad(
                    for: identity,
                    preservingError: hadNewerWriteFailure ? errorMessage : preservingError
                )
            }
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, loadSequence == sequence, requestIdentity() == identity else { return }
            isAuthorized = false
            supportedKeys = []
            loadedIdentity = nil
            if writeFailureCount == startWriteFailureCount {
                errorMessage = preservingError ?? ErrorState(error).message
            }
            if deferredWrites.contains(where: { $0.key.identity == identity })
                || reconcilingKeys.contains(where: { $0.identity == identity }) {
                writeFailureCount += 1
            }
        }
    }

    private func applyOptimistic(_ value: SettingJSONValue, for key: PreferenceKey) {
        switch key {
        case .uiNextUpMode:
            if let mode = value.stringValue.flatMap(NextUpMode.init(rawValue:)) {
                nextUpMode = mode
            }
        case .uiNextUpNewReleasesFirst:
            if let enabled = value.boolValue {
                newReleasesFirst = enabled
            }
        case .uiNextUpRewatch:
            if let enabled = value.boolValue {
                rewatchNextUp = enabled
            }
        case .homeHideWatchedItems:
            if let enabled = value.boolValue {
                hideWatchedItems = enabled
            }
        default:
            break
        }
    }

    private func confirm(_ value: SettingJSONValue, for key: PreferenceKey) {
        switch key {
        case .uiNextUpMode:
            if let mode = value.stringValue.flatMap(NextUpMode.init(rawValue:)) {
                confirmedNextUpMode = mode
            }
        case .uiNextUpNewReleasesFirst:
            if let enabled = value.boolValue {
                confirmedNewReleasesFirst = enabled
            }
        case .uiNextUpRewatch:
            if let enabled = value.boolValue {
                confirmedRewatchNextUp = enabled
            }
        case .homeHideWatchedItems:
            if let enabled = value.boolValue {
                confirmedHideWatchedItems = enabled
            }
        default:
            break
        }
    }

    private func revertToConfirmed(for key: PreferenceKey) {
        switch key {
        case .uiNextUpMode:
            nextUpMode = confirmedNextUpMode
        case .uiNextUpNewReleasesFirst:
            newReleasesFirst = confirmedNewReleasesFirst
        case .uiNextUpRewatch:
            rewatchNextUp = confirmedRewatchNextUp
        case .homeHideWatchedItems:
            hideWatchedItems = confirmedHideWatchedItems
        default:
            break
        }
    }

    func setNextUpMode(_ mode: NextUpMode) {
        guard canEdit(.uiNextUpMode), mode != nextUpMode, let identity = loadedIdentity else { return }
        nextUpMode = mode
        enqueueWrite(
            key: .uiNextUpMode,
            value: .string(mode.rawValue),
            identity: identity
        )
    }

    func setNewReleasesFirst(_ enabled: Bool) {
        guard canEdit(.uiNextUpNewReleasesFirst), enabled != newReleasesFirst, let identity = loadedIdentity else { return }
        newReleasesFirst = enabled
        enqueueWrite(
            key: .uiNextUpNewReleasesFirst,
            value: .bool(enabled),
            identity: identity
        )
    }

    func setRewatchNextUp(_ enabled: Bool) {
        guard canEdit(.uiNextUpRewatch), enabled != rewatchNextUp, let identity = loadedIdentity else { return }
        rewatchNextUp = enabled
        enqueueWrite(
            key: .uiNextUpRewatch,
            value: .bool(enabled),
            identity: identity
        )
    }

    func setHideWatchedItems(_ enabled: Bool) {
        guard canEdit(.homeHideWatchedItems), enabled != hideWatchedItems, let identity = loadedIdentity else { return }
        hideWatchedItems = enabled
        enqueueWrite(
            key: .homeHideWatchedItems,
            value: .bool(enabled),
            identity: identity
        )
    }

    /// Waits for any queued preference writes (including recovery loads and
    /// retried deferred writes) to settle before closing Options.
    /// Returns `false` once when any unacknowledged write failed so the user
    /// sees `errorMessage`; a subsequent Done tap with no new failure closes cleanly.
    func waitForPendingWrites() async -> Bool {
        let failureCountAtTap = writeFailureCount
        while queuedWriteCount > 0 || recoveryLoadCount > 0 || activeLoadCount > 0 {
            await withCheckedContinuation { continuation in
                writeWaiters.append(continuation)
            }
        }
        if writeFailureCount > acknowledgedFailureCount || writeFailureCount > failureCountAtTap {
            acknowledgedFailureCount = writeFailureCount
            return false
        }
        return true
    }

    private func resumeWriteWaitersIfIdle() {
        guard queuedWriteCount == 0,
              recoveryLoadCount == 0,
              activeLoadCount == 0,
              !writeWaiters.isEmpty else { return }
        let waiters = writeWaiters
        writeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func scheduleRecoveryLoad(
        for expectedIdentity: HTTPRequestIdentity,
        preservingError: String?
    ) {
        let scheduledFailureCount = writeFailureCount
        recoveryLoadCount += 1
        Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.recoveryLoadCount = max(0, self.recoveryLoadCount - 1)
                    self.resumeWriteWaitersIfIdle()
                }
            }
            guard let self, self.requestIdentity() == expectedIdentity else { return }
            await self.load(
                preservingError: preservingError,
                scheduledAtFailureCount: scheduledFailureCount
            )
        }
    }

    private func enqueueWrite(
        key: PreferenceKey,
        value: SettingJSONValue,
        identity: HTTPRequestIdentity
    ) {
        let scope = KeyScope(identity: identity, key: key)
        let generation = keyGeneration[scope, default: 0] + 1
        keyGeneration[scope] = generation
        deferredWrites.removeValue(forKey: scope)
        if queuedWriteCount == 0 && recoveryLoadCount == 0 {
            errorMessage = nil
            acknowledgedFailureCount = writeFailureCount
        }
        queuedWriteCount += 1
        pendingWrites[scope, default: 0] += 1
        let previous = keyWriteTail[scope]
        keyWriteTail[scope] = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            var dispatched = false
            var shouldScheduleRecoveryLoad = false
            defer {
                self.pendingWrites[scope] = max(0, self.pendingWrites[scope, default: 0] - 1)
                if dispatched {
                    self.settledWrites[scope, default: 0] += 1
                }
                if shouldScheduleRecoveryLoad, self.requestIdentity() == identity {
                    // Increment `recoveryLoadCount` before decrementing `queuedWriteCount`
                    // so Done never observes an idle gap before the recovery load retries
                    // an owed deferred write.
                    self.scheduleRecoveryLoad(for: identity, preservingError: self.errorMessage)
                }
                self.queuedWriteCount = max(0, self.queuedWriteCount - 1)
                self.resumeWriteWaitersIfIdle()
            }
            // Skip obsolete writes superseded while waiting.
            guard self.keyGeneration[scope] == generation else { return }
            // If authorization is temporarily unavailable (including after a
            // profile switch or while this key is reconciling), retain the
            // user's latest intent as pure data partitioned by `scope`, lock
            // the key, and schedule a recovery load if `identity` is still
            // active. Once `load()` confirms authorization for `identity`, it
            // retries this owed write automatically.
            guard self.isAuthorizedForWrite(key, identity: identity) else {
                self.deferredWrites[scope] = DeferredWrite(
                    generation: generation,
                    value: value
                )
                self.reconcilingKeys.insert(scope)
                if self.requestIdentity() == identity {
                    shouldScheduleRecoveryLoad = true
                }
                return
            }
            dispatched = true
            self.activeWriteCount += 1
            self.isSaving = true
            defer {
                self.activeWriteCount = max(0, self.activeWriteCount - 1)
                self.isSaving = self.activeWriteCount > 0
            }
            do {
                let targetRevision = SessionConfiguration.shared.playTargetRevision
                let isLatest: @MainActor () -> Bool = { [weak self] in
                    self?.keyGeneration[scope] == generation
                        && self?.isAuthorizedForWrite(key, identity: identity) == true
                }
                switch key {
                case .standard(let standard):
                    try await self.writer.write(
                        standard, value: value, profileId: identity.profileId, requestIdentity: identity,
                        reportsUncertainRefusal: true, isLatest: isLatest
                    )
                case .uiNextUpRewatch:
                    guard let enabled = value.boolValue else { throw SettingsAPIError.unknownSetting(key: key.rawValue) }
                    try await self.writer.writeWithRetry(
                        name: key.rawValue, reportsUncertainRefusal: true, isLatest: isLatest
                    ) { [transport = self.transport] in
                        try await transport.setNextUpRewatch(enabled, identity: identity)
                    }
                }
                if self.requestIdentity() == identity {
                    if key == .uiNextUpRewatch {
                        SessionConfiguration.shared.rewatchChanged(value.boolValue, since: targetRevision)
                    } else {
                        HomeSectionsEditorModel.refreshScope(.home)
                    }
                }
                guard self.isAuthorizedForWrite(key, identity: identity) else {
                    self.reconcilingKeys.insert(scope)
                    if self.requestIdentity() == identity {
                        shouldScheduleRecoveryLoad = true
                    }
                    return
                }
                self.confirm(value, for: key)
                self.uncertainConfirmedKeys.remove(scope)
                self.reconcilingKeys.remove(scope)
            } catch is ProfileSettingsWriter.Superseded {
                // A superseded attempt may still have landed on the server;
                // mark the confirmed baseline uncertain until a newer write
                // succeeds or a fresh load reconciles the authoritative value.
                // When no newer write exists for this key (authorization
                // dropped mid-backoff), retain the desired edit in
                // `deferredWrites` so recovery replays it once authorization
                // returns (or reports failure if recovery cannot send it).
                self.uncertainConfirmedKeys.insert(scope)
                guard self.keyGeneration[scope] == generation else { return }
                self.deferredWrites[scope] = DeferredWrite(
                    generation: generation,
                    value: value
                )
                self.reconcilingKeys.insert(scope)
                if self.requestIdentity() == identity {
                    shouldScheduleRecoveryLoad = true
                }
                return
            } catch let held as ProfileSettingsWriter.HeldChange {
                // Automatic retries were exhausted and the server may already
                // hold the new value; record uncertainty even if a newer write
                // superseded this generation, and lock + reconcile if latest.
                self.uncertainConfirmedKeys.insert(scope)
                guard self.keyGeneration[scope] == generation else { return }
                let message = ErrorState(held.cause).message
                self.reconcilingKeys.insert(scope)
                if self.requestIdentity() == identity {
                    self.writeFailureCount += 1
                    self.errorMessage = message
                    shouldScheduleRecoveryLoad = true
                }
            } catch let refusal as ProfileSettingsWriter.UncertainRefusal {
                // A later refusal followed an earlier retryable attempt that
                // may have applied; record uncertainty and reconcile from the
                // server rather than rolling back blindly.
                self.uncertainConfirmedKeys.insert(scope)
                guard self.keyGeneration[scope] == generation else { return }
                let message = ErrorState(refusal.cause).message
                self.reconcilingKeys.insert(scope)
                if self.requestIdentity() == identity {
                    self.writeFailureCount += 1
                    self.errorMessage = message
                    shouldScheduleRecoveryLoad = true
                }
            } catch {
                guard self.keyGeneration[scope] == generation else { return }
                let message = ErrorState(error).message
                if self.requestIdentity() == identity {
                    self.writeFailureCount += 1
                    self.errorMessage = message
                }
                if !self.isAuthorizedForWrite(key, identity: identity)
                    || self.uncertainConfirmedKeys.contains(scope) {
                    // Authorization was unavailable when this rejection arrived
                    // (so an in-flight recovery read may skip installing this key
                    // because `settledWrites` incremented), or an earlier write
                    // left server state uncertain. Lock the key in `reconcilingKeys`
                    // so it cannot become editable with a stale optimistic value
                    // before an authoritative reload reconciles it.
                    self.reconcilingKeys.insert(scope)
                    if self.requestIdentity() == identity {
                        shouldScheduleRecoveryLoad = true
                    }
                } else {
                    self.revertToConfirmed(for: key)
                }
            }
        }
    }
}
