#if os(iOS)
import CarPlay

/// Lists the books of one catalog query in a CarPlay list: a Home row in
/// full, an author's or a series' books, a collection. "More" reads the next
/// page into the same list, appending while the car has room and otherwise
/// replacing the rows, so every book stays reachable without pushing a
/// screen.
@MainActor
final class CarPlayBookPager {
    private weak var template: CPListTemplate?
    private weak var controller: CarPlayController?
    private let expectedScope: AccountScope?
    private let expectedGeneration: Int
    private let query: APIv2CatalogQuery
    private let libraryId: Int?
    private var rows: [CarPlayBookRow] = []
    /// Books read but not shown yet: the car can lower its row limit while
    /// driving, after a larger page was asked for. "More" shows them before
    /// reading the next page.
    private var held: [CarPlayBookRow] = []
    private var continuation: APIv2CatalogContinuation?
    private var task: Task<Void, Never>?

    /// Maximum consecutive server pages with zero displayable audiobooks to
    /// skip automatically before stopping and offering More.
    private static let maxEmptyFilteredPages = 5

    init(template: CPListTemplate, query: APIv2CatalogQuery, libraryId: Int?, controller: CarPlayController) {
        var query = query
        query.limit = Self.pageSize
        self.template = template
        self.query = query
        self.libraryId = libraryId
        self.controller = controller
        self.expectedScope = controller.activeScope
        self.expectedGeneration = controller.activeScopeGeneration
        // The template keeps its pager while it is on screen.
        template.userInfo = self
    }

    func loadFirstPage() {
        task?.cancel()
        task = Task { [weak self, query] in
            guard let self else { return }
            await self.fetchPages(startsOver: true) {
                try await SiloAPI.shared.catalogPage(query)
            }
        }
    }

    private func loadNextPage(completion: @escaping () -> Void) {
        if !held.isEmpty {
            let pending = held
            held = []
            show(pending, startsOver: false)
            return completion()
        }
        guard let nextContinuation = continuation else { return completion() }
        task?.cancel()
        task = Task { [weak self] in
            defer { completion() }
            guard let self else { return }
            await self.fetchPages(startsOver: false) {
                try await SiloAPI.shared.nextCatalogPage(nextContinuation)
            }
        }
    }

    /// Fetches a page and, if filtering out non-audiobooks leaves no new rows
    /// while more server pages exist, advances up to `maxEmptyFilteredPages`
    /// times so mixed-type feeds don't strand the driver on an empty screen.
    private func fetchPages(
        startsOver initialStartsOver: Bool,
        initialFetch: () async throws -> CatalogListPage
    ) async {
        var startsOver = initialStartsOver
        var emptyAttempts = 0
        var nextFetch = initialFetch
        while true {
            guard !Task.isCancelled,
                  controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                return
            }
            let page: CatalogListPage
            do {
                page = try await nextFetch()
            } catch {
                // While the scope is still the same, a changed owner only means
                // that the profile's PIN was checked again. Retry then reads
                // under the new proof.
                guard !Task.isCancelled,
                      !(error is CancellationError),
                      controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                    return
                }
                showFailure()
                return
            }
            guard !Task.isCancelled,
                  controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                return
            }
            let reset = startsOver || page.startsOver
            let next = page.response.hasMore != false ? page.continuation : nil
            continuation = next
            let mapped = CarPlayLibraryModel.libraryRows(
                page.response.items,
                libraryId: libraryId,
                locale: AppLanguage.formattingLocale
            )
            let fresh = reset ? mapped : mapped.filter { row in !rows.contains { $0.contentId == row.contentId } }
            if fresh.isEmpty, let followUp = next, emptyAttempts < Self.maxEmptyFilteredPages {
                emptyAttempts += 1
                startsOver = reset
                nextFetch = { try await SiloAPI.shared.nextCatalogPage(followUp) }
                continue
            }
            show(mapped, startsOver: reset)
            return
        }
    }

    private func showFailure() {
        guard let template, let controller else { return }
        if rows.isEmpty {
            CarPlayTemplates.showFailure(template) { [weak self, weak template] in
                if let template { CarPlayTemplates.showLoading(template) }
                self?.loadFirstPage()
            }
        } else {
            // Keep visible rows and `continuation` intact so tapping More again
            // retries the failed page, while telling the driver why it stalled.
            CarPlayTemplates.showAlert(
                AppLanguage.string(.settingsProfilePrefsUnreachable),
                on: controller.interfaceController
            )
        }
    }

    /// Appends `newRows` while the car has room, otherwise shows them in
    /// place of the rows listed; what does not fit waits in `held`.
    private func show(_ newRows: [CarPlayBookRow], startsOver: Bool) {
        guard let template, let controller,
              controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        let capacity = CarPlayLibraryModel.pageSize(maximumItemCount: CPListTemplate.maximumItemCount, reservingMoreRow: true)
        let fresh = startsOver ? newRows : newRows.filter { row in !rows.contains { $0.contentId == row.contentId } }
        if startsOver {
            rows = Array(fresh.prefix(capacity))
            held = Array(fresh.dropFirst(capacity))
        } else if fresh.isEmpty {
            // Keep trimmed rows in `held` when driving shrinks `capacity` so
            // they stay reachable via More instead of being discarded.
            held = Array(rows.dropFirst(capacity))
            rows = Array(rows.prefix(capacity))
        } else if rows.count + fresh.count <= capacity {
            rows += fresh
            held = []
        } else {
            rows = Array(fresh.prefix(capacity))
            held = Array(fresh.dropFirst(capacity))
        }
        var items = rows.map(controller.bookItem)
        if continuation != nil || !held.isEmpty {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                guard let self else { return completion() }
                self.loadNextPage(completion: completion)
            })
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }

    /// One request's worth: the room the car leaves, at most a phone page.
    static var pageSize: Int {
        min(50, CarPlayLibraryModel.pageSize(maximumItemCount: CPListTemplate.maximumItemCount, reservingMoreRow: true))
    }
}
#endif
