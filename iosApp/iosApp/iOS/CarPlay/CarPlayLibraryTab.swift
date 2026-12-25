#if os(iOS)
import CarPlay

/// The Library tab: ways into the current audiobook library. Search (iOS 27
/// and later), every audiobook A–Z, Authors, Narrators, Series, Collections,
/// Want to Listen and Favorites. Each list stays within CarPlay's five
/// screens: this tab, a list, an author's or a series' books, Now Playing,
/// then Chapters or More.
@MainActor
final class CarPlayLibraryTab {
    let template: CPListTemplate
    private weak var controller: CarPlayController?
    private var search: CarPlaySearch?

    init(controller: CarPlayController) {
        self.controller = controller
        template = CarPlayController.tabTemplate(
            title: AppLanguage.string(.libraryLibraryTab),
            systemImage: "books.vertical.fill"
        )
    }

    /// Lists the ways into `library`, or says there is none.
    func show(_ library: Library?) {
        // A tab bar can occupy the space for custom navigation buttons.
        let expectedScope = controller?.activeScope
        let expectedGeneration = controller?.activeScopeGeneration ?? 0
        let accounts = menuItem(AppLanguage.string(.accountsChangeAccountNavigationTitle), symbol: "person.crop.circle",
                                expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            guard let expectedScope else { return }
            self?.controller?.showAccounts(scope: expectedScope, generation: expectedGeneration)
        }
        guard let library else {
            template.updateSections([CPListSection(items: [accounts],
                                                   header: AppLanguage.string(.libraryNoLibrariesOfTypeAudiobooks),
                                                   sectionIndexTitle: nil)])
            return
        }
        var items: [CPListItem] = []
        if #available(iOS 27.0, *) {
            items.append(menuItem(AppLanguage.string(.tabSearch), symbol: "magnifyingglass",
                                  expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
                self?.openSearch(library)
            })
        }
        items.append(menuItem(AppLanguage.string(.libraryKindAudiobooks), symbol: "book.closed",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openAllBooks(library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookAuthors), symbol: "person.2",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openNames(.authors, in: library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookNarrators), symbol: "mic",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openNames(.narrators, in: library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookSeries), symbol: "books.vertical",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openNames(.series, in: library)
        })
        items.append(menuItem(AppLanguage.string(.libraryCollections), symbol: "rectangle.stack",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openCollections(library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookWantToListen), symbol: "bookmark",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openStatus(.watchlist, title: AppLanguage.string(.detailAudiobookWantToListen), in: library)
        })
        items.append(menuItem(AppLanguage.string(.personalFavoritesTitle), symbol: "heart",
                              expectedScope: expectedScope, expectedGeneration: expectedGeneration) { [weak self] in
            self?.openStatus(.favorited, title: AppLanguage.string(.personalFavoritesTitle), in: library)
        })
        items.append(accounts)
        CarPlayTemplates.show(
            [CPListSection(items: Array(items.prefix(CPListTemplate.maximumItemCount)), header: library.name, sectionIndexTitle: nil)],
            in: template,
            emptyTitle: AppLanguage.string(.rowPageEmpty)
        )
    }

    private func menuItem(
        _ title: String,
        symbol: String,
        expectedScope: AccountScope?,
        expectedGeneration: Int,
        action: @escaping () -> Void
    ) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil, image: UIImage(systemName: symbol))
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                guard let self,
                      self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                    return
                }
                action()
            }
            completion()
        }
        return item
    }

    /// A new list, loading, on top of this one; nil when the car's limit of
    /// screens is reached.
    private func push(_ title: String) -> CPListTemplate? {
        guard let controller else { return nil }
        let template = CPListTemplate(title: title, sections: [])
        CarPlayTemplates.showLoading(template)
        return CarPlayTemplates.push(template, on: controller.interfaceController) ? template : nil
    }

    // MARK: - Search

    private func openSearch(_ library: Library) {
        guard let controller else { return }
        let search = CarPlaySearch(libraryId: library.id, controller: controller)
        guard CarPlayTemplates.push(search.template, on: controller.interfaceController) else { return }
        self.search = search
    }

    // MARK: - Every audiobook, A–Z

    /// Title order. When the server can count titles by letter and the
    /// library outgrows one list, it opens on the letters.
    private func openAllBooks(_ library: Library) {
        guard let template = push(AppLanguage.string(.libraryKindAudiobooks)) else { return }
        loadAllBooks(library, into: template)
    }

    private func loadAllBooks(_ library: Library, into template: CPListTemplate) {
        guard let controller else { return }
        let expectedScope = controller.activeScope
        let expectedGeneration = controller.activeScopeGeneration
        var state = CatalogFilterState()
        state.sort = .title
        let query = CatalogQueryBuilder.build(
            state, libraryId: library.id, mediaType: .audiobook,
            limit: CarPlayBookPager.pageSize, includeType: false
        )
        Task { [weak self, weak template] in
            guard let self, let template, let controller = self.controller else { return }
            let letters: APIv2CatalogLetters?
            do {
                letters = try await SiloAPI.shared.catalogLetters(query)
            } catch {
                guard !Task.isCancelled,
                      !CarPlayTemplates.isStaleOwnerError(error),
                      controller.isActiveScope(expectedScope, generation: expectedGeneration) else {
                    return
                }
                CarPlayTemplates.showFailure(template) { [weak self, weak template] in
                    guard let self, let template,
                          self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
                    CarPlayTemplates.showLoading(template)
                    self.loadAllBooks(library, into: template)
                }
                return
            }
            guard !Task.isCancelled,
                  controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
            guard let letters, letters.total > CPListTemplate.maximumItemCount else {
                CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller)
                    .loadFirstPage()
                return
            }
            let rawLetters = letters.letters.map { ($0.letter, $0.count, $0.position) }
            CarPlayLetterBrowser(template: template, letters: rawLetters, controller: controller) { [weak controller] group, offset, limit, displayedIds in
                guard let controller,
                      controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return nil }
                return await Self.loadLetterBookPage(
                    group: group,
                    offset: offset,
                    limit: limit,
                    displayedIds: displayedIds,
                    letters: letters,
                    baseQuery: query,
                    libraryId: library.id,
                    controller: controller,
                    expectedScope: expectedScope,
                    expectedGeneration: expectedGeneration
                )
            }.showLetters()
        }
    }

    /// Walks the concrete catalog runs for `group` from `offset`, advancing by
    /// raw catalog positions so non-contiguous collation runs and filtered/
    /// duplicate items never spill into neighboring letters or strand paging.
    private static func loadLetterBookPage(
        group: CarPlayLetterGroup,
        offset: Int,
        limit: Int,
        displayedIds: Set<String>,
        letters: APIv2CatalogLetters,
        baseQuery: APIv2CatalogQuery,
        libraryId: Int,
        controller: CarPlayController,
        expectedScope: AccountScope?,
        expectedGeneration: Int
    ) async -> CarPlayLetterBrowser.Page? {
        let ranges = CarPlayLibraryModel.letterRanges(for: group.letters, in: letters)
        let totalCount = ranges.reduce(0) { $0 + $1.count }
        guard offset >= 0, offset < totalCount, limit > 0 else {
            return CarPlayLetterBrowser.Page(entries: [], nextOffset: min(max(0, offset), totalCount), hasMore: false)
        }
        var cursor = offset
        var entries: [CarPlayLetterBrowser.Entry] = []
        var seenIds = displayedIds
        var fetches = 0
        var reachedCatalogEnd = false
        let maxFetches = 4
        let locale = AppLanguage.formattingLocale

        while entries.count < limit, cursor < totalCount, fetches < maxFetches, !reachedCatalogEnd {
            let remaining = limit - entries.count
            let plan = CarPlayLibraryModel.letterRunSlices(ranges: ranges, offset: cursor, limit: remaining)
            guard !plan.slices.isEmpty else { break }
            for slice in plan.slices where entries.count < limit && fetches < maxFetches {
                fetches += 1
                var window = baseQuery
                window.seek = slice.lowerBound
                window.limit = slice.count
                let page: CatalogListPage
                do {
                    page = try await SiloAPI.shared.catalogPage(window)
                } catch {
                    if CarPlayTemplates.isStaleOwnerError(error) ||
                       !controller.isActiveScope(expectedScope, generation: expectedGeneration) {
                        return nil
                    }
                    return entries.isEmpty
                        ? nil
                        : CarPlayLetterBrowser.Page(entries: entries, nextOffset: cursor, hasMore: cursor < totalCount)
                }
                guard !Task.isCancelled,
                      controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return nil }
                let rawItems = page.response.items
                if rawItems.isEmpty {
                    cursor += slice.count
                    reachedCatalogEnd = true
                    break
                }
                var consumed = 0
                for (index, item) in rawItems.enumerated() {
                    consumed = index + 1
                    let afterItemOffset = cursor + consumed
                    guard let row = CarPlayLibraryModel.libraryRows([item], libraryId: libraryId, locale: locale).first,
                          seenIds.insert(row.contentId).inserted else {
                        continue
                    }
                    entries.append(CarPlayLetterBrowser.Entry(
                        id: row.contentId,
                        item: controller.bookItem(row),
                        nextOffset: afterItemOffset
                    ))
                    if entries.count >= limit { break }
                }
                cursor += consumed
                if consumed == rawItems.count, rawItems.count < slice.count {
                    reachedCatalogEnd = true
                    break
                }
            }
        }
        return CarPlayLetterBrowser.Page(
            entries: entries,
            nextOffset: cursor,
            hasMore: cursor < totalCount && !reachedCatalogEnd
        )
    }

    // MARK: - Authors and series

    enum NameKind {
        case authors, narrators, series

        var title: String {
            switch self {
            case .authors: AppLanguage.string(.detailAudiobookAuthors)
            case .narrators: AppLanguage.string(.detailAudiobookNarrators)
            case .series: AppLanguage.string(.detailAudiobookSeries)
            }
        }

        func names(in facets: CatalogFacets) -> [String] {
            switch self {
            case .authors: facets.authors
            case .narrators: facets.narrators
            case .series: facets.series
            }
        }
    }

    /// The library's authors or series from its filter vocabulary, A–Z.
    /// Short lists show whole with the car's letter index; long ones open on
    /// the letters.
    private func openNames(_ kind: NameKind, in library: Library) {
        guard let template = push(kind.title) else { return }
        loadNames(kind, in: library, into: template)
    }

    private func loadNames(_ kind: NameKind, in library: Library, into template: CPListTemplate) {
        guard let controller else { return }
        let expectedScope = controller.activeScope
        let expectedGeneration = controller.activeScopeGeneration
        Task { [weak self, weak template] in
            guard let self, let template, let controller = self.controller else { return }
            let facets: CatalogFacets
            do {
                facets = try await FacetLoader.shared.facets(libraryId: library.id, includeTechnical: false)
            } catch {
                guard !Task.isCancelled,
                      !CarPlayTemplates.isStaleOwnerError(error),
                      controller.isActiveScope(expectedScope, generation: expectedGeneration) else {
                    return
                }
                CarPlayTemplates.showFailure(template) { [weak self, weak template] in
                    guard let self, let template,
                          self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
                    CarPlayTemplates.showLoading(template)
                    self.loadNames(kind, in: library, into: template)
                }
                return
            }
            guard !Task.isCancelled,
                  controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
            let locale = AppLanguage.formattingLocale
            let lettered = CarPlayLibraryModel.lettered(kind.names(in: facets), locale: locale)
            let total = lettered.reduce(0) { $0 + $1.names.count }
            // Whole, with the car's letter index, only when every name and
            // every letter's section fits; otherwise letters first.
            if total <= CPListTemplate.maximumItemCount, lettered.count <= CPListTemplate.maximumSectionCount {
                CarPlayTemplates.show(
                    lettered.map { group in
                        CPListSection(
                            items: group.names.map {
                                self.nameItem($0, kind: kind, library: library,
                                              expectedScope: expectedScope, expectedGeneration: expectedGeneration)
                            },
                            header: group.letter,
                            sectionIndexTitle: group.letter
                        )
                    },
                    in: template,
                    emptyTitle: AppLanguage.string(.rowPageEmpty)
                )
                return
            }
            let names = Dictionary(uniqueKeysWithValues: lettered.map { ($0.letter, $0.names) })
            let rawLetters = lettered.map { ($0.letter, $0.names.count, nil as Int?) }
            CarPlayLetterBrowser(template: template, letters: rawLetters, controller: controller) { [weak self] group, offset, limit, _ in
                guard let self,
                      self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                    return nil
                }
                let all = group.letters.flatMap { names[$0] ?? [] }
                let window = Array(all.dropFirst(offset).prefix(limit))
                let entries = window.enumerated().map { index, name in
                    CarPlayLetterBrowser.Entry(
                        item: self.nameItem(name, kind: kind, library: library,
                                            expectedScope: expectedScope, expectedGeneration: expectedGeneration),
                        nextOffset: offset + index + 1
                    )
                }
                return CarPlayLetterBrowser.Page(
                    entries: entries,
                    nextOffset: offset + window.count,
                    hasMore: offset + window.count < all.count
                )
            }.showLetters()
        }
    }

    private func nameItem(
        _ name: String,
        kind: NameKind,
        library: Library,
        expectedScope: AccountScope?,
        expectedGeneration: Int
    ) -> CPListItem {
        let item = CPListItem(text: name, detailText: nil)
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                guard let self,
                      self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                    return
                }
                self.openBooks(named: name, kind: kind, in: library)
            }
            completion()
        }
        return item
    }

    /// An author's or narrator's books in title order, or a series' books in
    /// series order.
    private func openBooks(named name: String, kind: NameKind, in library: Library) {
        var state = CatalogFilterState()
        switch kind {
        case .authors:
            state.authors = [name]
            state.sort = .title
        case .narrators:
            state.narrators = [name]
            state.sort = .title
        case .series:
            state.seriesNames = [name]
            state.sort = .series
        }
        openBooks(title: name, state: state, in: library)
    }

    /// The profile's Want to Listen or Favorites in this library, most
    /// recently added first.
    private func openStatus(_ status: WatchStatusFilter, title: String, in library: Library) {
        var state = CatalogFilterState()
        state.watchStatus = status
        state.sort = .addedAt
        openBooks(title: title, state: state, in: library)
    }

    private func openBooks(title: String, state: CatalogFilterState, in library: Library) {
        guard let controller, let template = push(title) else { return }
        let query = CatalogQueryBuilder.build(
            state, libraryId: library.id, mediaType: .audiobook,
            limit: CarPlayBookPager.pageSize, includeType: false
        )
        CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller)
            .loadFirstPage()
    }

    // MARK: - Collections

    private func openCollections(_ library: Library) {
        guard let template = push(AppLanguage.string(.libraryCollections)) else { return }
        loadCollections(library, into: template)
    }

    /// Reads the library's collections once, then hands paging to a local
    /// template-owned pager so tapping "More" never re-fetches from the network.
    private func loadCollections(_ library: Library, into template: CPListTemplate) {
        guard let controller else { return }
        let expectedScope = controller.activeScope
        let expectedGeneration = controller.activeScopeGeneration
        Task { [weak self, weak template] in
            guard let self, let template, let controller = self.controller else { return }
            let response: LibraryCollectionsResponse
            do {
                response = try await SiloAPI.shared.libraryCollections(libraryId: library.id)
            } catch {
                guard !Task.isCancelled,
                      !CarPlayTemplates.isStaleOwnerError(error),
                      controller.isActiveScope(expectedScope, generation: expectedGeneration) else {
                    return
                }
                CarPlayTemplates.showFailure(template) { [weak self, weak template] in
                    guard let self, let template,
                          self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
                    CarPlayTemplates.showLoading(template)
                    self.loadCollections(library, into: template)
                }
                return
            }
            guard !Task.isCancelled,
                  controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
            let pager = CarPlayCollectionsPager(
                template: template,
                collections: response.collections,
                controller: controller,
                expectedScope: expectedScope,
                expectedGeneration: expectedGeneration
            ) { [weak self] collection in
                self?.openCollection(collection, in: library)
            }
            pager.show(offset: 0)
        }
    }

    /// A collection can also hold ebooks and books of other libraries; this
    /// one shows the audiobooks of `library`.
    private func openCollection(_ collection: LibraryCollection, in library: Library) {
        guard let controller, let template = push(collection.name) else { return }
        var query = APIv2CatalogQuery.collectionItems(
            kind: collection.kind ?? .regular,
            collectionId: collection.id,
            limit: CarPlayBookPager.pageSize
        )
        query.type = "audiobook"
        query.libraryId = String(library.id)
        CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller)
            .loadFirstPage()
    }
}

/// Pages a fetched collections array locally inside one CarPlay list template.
@MainActor
private final class CarPlayCollectionsPager {
    private weak var template: CPListTemplate?
    private weak var controller: CarPlayController?
    private let expectedScope: AccountScope?
    private let expectedGeneration: Int
    private let collections: [LibraryCollection]
    private let onSelect: (LibraryCollection) -> Void

    init(
        template: CPListTemplate,
        collections: [LibraryCollection],
        controller: CarPlayController,
        expectedScope: AccountScope?,
        expectedGeneration: Int,
        onSelect: @escaping (LibraryCollection) -> Void
    ) {
        self.template = template
        self.collections = collections
        self.controller = controller
        self.expectedScope = expectedScope
        self.expectedGeneration = expectedGeneration
        self.onSelect = onSelect
        template.userInfo = self
    }

    func show(offset: Int) {
        guard let template,
              controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
        let window = CarPlayLibraryModel.window(
            count: collections.count,
            offset: offset,
            maximumItemCount: CPListTemplate.maximumItemCount
        )
        var items = collections[window.range].map { collection in
            let item = CPListItem(
                text: collection.name,
                detailText: collection.itemCount.map { LocaleFormat.groupedCount($0) }
            )
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self,
                          self.controller?.isActiveScope(self.expectedScope, generation: self.expectedGeneration) == true else {
                        return
                    }
                    self.onSelect(collection)
                }
                completion()
            }
            return item
        }
        if let next = window.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                self?.show(offset: next)
                completion()
            })
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }
}
#endif
