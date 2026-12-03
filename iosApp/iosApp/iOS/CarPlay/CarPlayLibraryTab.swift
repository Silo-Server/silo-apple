#if os(iOS)
import CarPlay

/// The Library tab: ways into the current audiobook library. Search (iOS 27
/// and later), every audiobook A–Z, Authors, Narrators, Series, Collections,
/// Want to Listen and Favorites. Each
/// list stays within CarPlay's five screens: this tab, a list, an author's
/// or a series' books, Now Playing, then Chapters or the sleep timer.
@MainActor
final class CarPlayLibraryTab {
    let template: CPListTemplate
    private weak var controller: CarPlayController?
    private var library: Library?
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
        self.library = library
        guard let library else {
            CarPlayTemplates.show([], in: template, emptyTitle: AppLanguage.string(.libraryNoLibrariesOfTypeAudiobooks))
            return
        }
        var items: [CPListItem] = []
        if #available(iOS 27.0, *) {
            items.append(menuItem(AppLanguage.string(.tabSearch), symbol: "magnifyingglass") { [weak self] in
                self?.openSearch(library)
            })
        }
        items.append(menuItem(AppLanguage.string(.libraryKindAudiobooks), symbol: "book.closed") { [weak self] in
            self?.openAllBooks(library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookAuthors), symbol: "person.2") { [weak self] in
            self?.openNames(.authors, in: library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookNarrators), symbol: "mic") { [weak self] in
            self?.openNames(.narrators, in: library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookSeries), symbol: "books.vertical") { [weak self] in
            self?.openNames(.series, in: library)
        })
        items.append(menuItem(AppLanguage.string(.libraryCollections), symbol: "rectangle.stack") { [weak self] in
            self?.openCollections(library)
        })
        items.append(menuItem(AppLanguage.string(.detailAudiobookWantToListen), symbol: "bookmark") { [weak self] in
            self?.openStatus(.watchlist, title: AppLanguage.string(.detailAudiobookWantToListen), in: library)
        })
        items.append(menuItem(AppLanguage.string(.personalFavoritesTitle), symbol: "heart") { [weak self] in
            self?.openStatus(.favorited, title: AppLanguage.string(.personalFavoritesTitle), in: library)
        })
        CarPlayTemplates.show(
            [CPListSection(items: Array(items.prefix(CPListTemplate.maximumItemCount)), header: library.name, sectionIndexTitle: nil)],
            in: template,
            emptyTitle: AppLanguage.string(.rowPageEmpty)
        )
    }

    private func menuItem(_ title: String, symbol: String, action: @escaping () -> Void) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil, image: UIImage(systemName: symbol))
        item.accessoryType = .disclosureIndicator
        item.handler = { _, completion in
            MainActor.assumeIsolated { action() }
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
        var state = CatalogFilterState()
        state.sort = .title
        let query = CatalogQueryBuilder.build(
            state, libraryId: library.id, mediaType: .audiobook,
            limit: CarPlayBookPager.pageSize, includeType: false
        )
        Task { [weak self] in
            guard let self, let controller = self.controller else { return }
            let letters = try? await SiloAPI.shared.catalogLetters(query)
            guard let letters, letters.total > CPListTemplate.maximumItemCount else {
                CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller)
                    .loadFirstPage()
                return
            }
            let groups = CarPlayLibraryModel.letterGroups(
                letters.letters.map { ($0.letter, $0.count, $0.position) },
                maximumRows: CPListTemplate.maximumItemCount
            )
            CarPlayLetterBrowser(template: template, groups: groups) { [weak controller] group, offset, limit in
                guard let controller, let start = group.position else { return nil }
                var window = query
                window.seek = start + offset
                window.limit = min(limit, group.count - offset)
                guard window.limit > 0, let page = try? await SiloAPI.shared.catalogPage(window) else { return nil }
                let rows = CarPlayLibraryModel.libraryRows(page.response.items, libraryId: library.id,
                                                           locale: AppLanguage.formattingLocale)
                return CarPlayLetterBrowser.Page(
                    items: rows.map(controller.bookItem),
                    hasMore: offset + rows.count < group.count && !rows.isEmpty
                )
            }.showLetters()
        }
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
        Task { [weak self] in
            guard let self else { return }
            guard let facets = try? await FacetLoader.shared.facets(libraryId: library.id, includeTechnical: false) else {
                CarPlayTemplates.showFailure(template) { [weak self] in
                    CarPlayTemplates.showLoading(template)
                    self?.loadNames(kind, in: library, into: template)
                }
                return
            }
            let locale = AppLanguage.formattingLocale
            let lettered = CarPlayLibraryModel.lettered(kind.names(in: facets), locale: locale)
            let total = lettered.reduce(0) { $0 + $1.names.count }
            if #available(iOS 18.4, *) { template.showsSpinnerWhileEmpty = false }
            template.emptyViewTitleVariants = [AppLanguage.string(.rowPageEmpty)]
            // Whole, with the car's letter index, only when every name and
            // every letter's section fits; otherwise letters first.
            if total <= CPListTemplate.maximumItemCount, lettered.count <= CPListTemplate.maximumSectionCount {
                template.updateSections(lettered.map { group in
                    CPListSection(
                        items: group.names.map { self.nameItem($0, kind: kind, library: library) },
                        header: group.letter,
                        sectionIndexTitle: group.letter
                    )
                })
                return
            }
            let names = Dictionary(uniqueKeysWithValues: lettered.map { ($0.letter, $0.names) })
            let groups = CarPlayLibraryModel.letterGroups(
                lettered.map { ($0.letter, $0.names.count, nil) },
                maximumRows: CPListTemplate.maximumItemCount
            )
            CarPlayLetterBrowser(template: template, groups: groups) { [weak self] group, offset, limit in
                guard let self else { return nil }
                let all = group.letters.flatMap { names[$0] ?? [] }
                let window = all.dropFirst(offset).prefix(limit)
                return CarPlayLetterBrowser.Page(
                    items: window.map { self.nameItem($0, kind: kind, library: library) },
                    hasMore: offset + window.count < all.count
                )
            }.showLetters()
        }
    }

    private func nameItem(_ name: String, kind: NameKind, library: Library) -> CPListItem {
        let item = CPListItem(text: name, detailText: nil)
        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated { self?.openBooks(named: name, kind: kind, in: library) }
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
        loadCollections(library, into: template, offset: 0)
    }

    /// The library's collections, a window at a time when they outnumber
    /// the car's rows.
    private func loadCollections(_ library: Library, into template: CPListTemplate, offset: Int) {
        Task { [weak self] in
            guard let self else { return }
            guard let response = try? await SiloAPI.shared.libraryCollections(libraryId: library.id) else {
                CarPlayTemplates.showFailure(template) { [weak self] in
                    CarPlayTemplates.showLoading(template)
                    self?.loadCollections(library, into: template, offset: offset)
                }
                return
            }
            let window = CarPlayLibraryModel.window(
                count: response.collections.count, offset: offset, maximumItemCount: CPListTemplate.maximumItemCount
            )
            var items = response.collections[window.range].map { collection in
                let item = CPListItem(
                    text: collection.name,
                    detailText: collection.itemCount.map { LocaleFormat.integer($0) }
                )
                item.accessoryType = .disclosureIndicator
                item.handler = { [weak self] _, completion in
                    MainActor.assumeIsolated { self?.openCollection(collection, in: library) }
                    completion()
                }
                return item
            }
            if let next = window.nextOffset {
                let more = CPListItem(text: AppLanguage.string(.detailMore), detailText: nil)
                more.handler = { [weak self] _, completion in
                    MainActor.assumeIsolated { self?.loadCollections(library, into: template, offset: next) }
                    completion()
                }
                items.append(more)
            }
            CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
        }
    }

    private func openCollection(_ collection: LibraryCollection, in library: Library) {
        guard let controller, let template = push(collection.name) else { return }
        let query = APIv2CatalogQuery.collectionItems(
            kind: collection.kind ?? .regular,
            collectionId: collection.id,
            limit: CarPlayBookPager.pageSize
        )
        CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller)
            .loadFirstPage()
    }
}
#endif
