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
    private let query: APIv2CatalogQuery
    private let libraryId: Int?
    private var rows: [CarPlayBookRow] = []
    /// Books read but not shown yet: the car can lower its row limit while
    /// driving, after a larger page was asked for. "More" shows them before
    /// reading the next page.
    private var held: [CarPlayBookRow] = []
    private var continuation: APIv2CatalogContinuation?
    private var task: Task<Void, Never>?

    init(template: CPListTemplate, query: APIv2CatalogQuery, libraryId: Int?, controller: CarPlayController) {
        var query = query
        query.limit = Self.pageSize
        self.template = template
        self.query = query
        self.libraryId = libraryId
        self.controller = controller
        // The template keeps its pager while it is on screen.
        template.userInfo = self
    }

    func loadFirstPage() {
        task = Task { [weak self, query] in
            let page = try? await SiloAPI.shared.catalogPage(query)
            self?.apply(page, startsOver: true)
        }
    }

    private func loadNextPage(completion: @escaping () -> Void) {
        if !held.isEmpty {
            show(held, startsOver: false)
            return completion()
        }
        guard let continuation else { return completion() }
        task?.cancel()
        task = Task { [weak self] in
            let page = try? await SiloAPI.shared.nextCatalogPage(continuation)
            self?.apply(page, startsOver: page?.startsOver ?? false)
            completion()
        }
    }

    private func apply(_ page: CatalogListPage?, startsOver: Bool) {
        guard !Task.isCancelled, let template else { return }
        guard let page else {
            // Only a first page that failed leaves nothing to show; a "More"
            // that failed keeps the books already listed.
            if rows.isEmpty {
                CarPlayTemplates.showFailure(template) { [weak self] in
                    CarPlayTemplates.showLoading(template)
                    self?.loadFirstPage()
                }
            }
            return
        }
        continuation = page.response.hasMore != false ? page.continuation : nil
        show(CarPlayLibraryModel.libraryRows(
            page.response.items,
            libraryId: libraryId,
            locale: AppLanguage.formattingLocale
        ), startsOver: startsOver)
    }

    /// Appends `newRows` while the car has room, otherwise shows them in
    /// place of the rows listed; what does not fit waits in `held`.
    private func show(_ newRows: [CarPlayBookRow], startsOver: Bool) {
        guard let template, let controller else { return }
        let capacity = CarPlayLibraryModel.pageSize(maximumItemCount: CPListTemplate.maximumItemCount, reservingMoreRow: true)
        let fresh = startsOver ? newRows : newRows.filter { row in !rows.contains { $0.contentId == row.contentId } }
        if !startsOver, rows.count + fresh.count <= capacity {
            rows += fresh
            held = []
        } else {
            rows = Array(fresh.prefix(capacity))
            held = Array(fresh.dropFirst(capacity))
        }
        var items = rows.map(controller.bookItem)
        if continuation != nil || !held.isEmpty, !rows.isEmpty {
            let more = CPListItem(text: AppLanguage.string(.detailMore), detailText: nil)
            more.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return completion() }
                    self.loadNextPage(completion: completion)
                }
            }
            items.append(more)
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }

    /// One request's worth: the room the car leaves, at most a phone page.
    static var pageSize: Int {
        min(50, CarPlayLibraryModel.pageSize(maximumItemCount: CPListTemplate.maximumItemCount, reservingMoreRow: true))
    }
}
#endif
