#if os(iOS)
import CarPlay

/// Search for audio apps, which CarPlay allows from iOS 27. It searches the
/// current audiobook library as the phone's search does and previews the book
/// chosen. Cars can turn the keyboard off while driving, so it is an extra
/// way in beside the Library lists, never the only one.
@MainActor
final class CarPlaySearch: NSObject {
    let template = CPSearchTemplate()
    private weak var controller: CarPlayController?
    private let expectedScope: AccountScope?
    private let expectedGeneration: Int
    private let libraryId: Int?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    /// The completion of the search in flight. A newer search or deallocation
    /// answers it (empty) so CarPlay's callback is never dropped uncalled.
    private var pendingCompletion: PendingSearchCompletion?
    /// The latest results, for the keyboard's Search button.
    private var results: [CarPlayBookRow] = []
    /// The latest search, when the server could not be reached for it.
    private var failedQuery: APIv2CatalogQuery?

    /// How long typing must pause before a search goes out.
    private static let debounce: Duration = .milliseconds(300)

    init(libraryId: Int?, controller: CarPlayController) {
        self.libraryId = libraryId
        self.controller = controller
        self.expectedScope = controller.activeScope
        self.expectedGeneration = controller.activeScopeGeneration
        super.init()
        template.delegate = self
    }

    private func search(_ text: String, completion: @escaping ([CPListItem]) -> Void) {
        searchTask?.cancel()
        pendingCompletion?.finish(with: [])
        pendingCompletion = nil
        results = []
        failedQuery = nil
        searchGeneration += 1
        let generation = searchGeneration
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
            return completion([])
        }
        let pending = PendingSearchCompletion(completion)
        pendingCompletion = pending
        var query = APIv2CatalogQuery.search(trimmed, type: nil, limit: max(1, min(50, CPListTemplate.maximumItemCount)))
        query.libraryId = libraryId.map(String.init)
        searchTask = Task { [weak self] in
            defer { pending.finish(with: []) }
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            let read: Result<CatalogListPage, Error>
            do {
                read = .success(try await SiloAPI.shared.catalogPage(query))
            } catch {
                read = .failure(error)
            }
            guard let self,
                  !Task.isCancelled,
                  self.searchGeneration == generation,
                  self.controller?.isActiveScope(self.expectedScope, generation: self.expectedGeneration) == true else {
                return
            }
            self.pendingCompletion = nil
            switch read {
            case .success(let page):
                self.results = CarPlayLibraryModel.libraryRows(
                    page.response.items,
                    libraryId: self.libraryId,
                    locale: AppLanguage.formattingLocale
                )
                pending.finish(with: self.results.map(self.resultItem))
            case .failure(let error):
                guard !CarPlayTemplates.isStaleOwnerError(error) else { return }
                self.failedQuery = query
                pending.finish(with: [self.failureItem(for: query)])
            }
        }
    }

    /// Stands in for the results of a search the server could not answer, so
    /// it doesn't look like a search without matches. Choosing it opens the
    /// results list, which reads them again with the query the row carries.
    private func failureItem(for query: APIv2CatalogQuery) -> CPListItem {
        let item = CPListItem(
            text: AppLanguage.string(.commonRetry),
            detailText: AppLanguage.string(.settingsProfilePrefsUnreachable)
        )
        item.userInfo = query
        return item
    }

    /// A result row. Its book travels with the row, so a tap previews it even
    /// when a newer search has replaced the results since.
    private func resultItem(_ row: CarPlayBookRow) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.detail)
        item.userInfo = row
        if let progress = row.progress { item.playbackProgress = CGFloat(progress) }
        controller?.loadArtwork(row.artworkURL, into: item)
        return item
    }

    /// The keyboard's Search button: the results as a list, the way Apple
    /// asks for, which also stays readable once the car hides the keyboard.
    private func showResultsList() {
        if let failedQuery { return retry(failedQuery) }
        guard let controller,
              controller.isActiveScope(expectedScope, generation: expectedGeneration),
              !results.isEmpty else { return }
        let list = CPListTemplate(title: AppLanguage.string(.tabSearch), sections: [])
        let pager = CarPlaySearchResultsPager(
            template: list,
            rows: results,
            controller: controller,
            expectedScope: expectedScope,
            expectedGeneration: expectedGeneration
        )
        pager.show(offset: 0)
        CarPlayTemplates.push(list, on: controller.interfaceController)
    }

    /// The results list for a search that failed. Its pager reads the search
    /// again and offers Retry while the server stays out of reach.
    private func retry(_ query: APIv2CatalogQuery) {
        guard let controller,
              controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        let list = CPListTemplate(title: AppLanguage.string(.tabSearch), sections: [])
        CarPlayTemplates.showLoading(list)
        CarPlayBookPager(template: list, query: query, libraryId: libraryId, controller: controller).loadFirstPage()
        CarPlayTemplates.push(list, on: controller.interfaceController)
    }
}

/// Ensures CarPlay's search completion handler is invoked exactly once, even
/// if the task cancels or `CarPlaySearch` is deallocated mid-flight.
private final class PendingSearchCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (([CPListItem]) -> Void)?

    init(_ completion: @escaping ([CPListItem]) -> Void) {
        self.completion = completion
    }

    func finish(with items: [CPListItem]) {
        let handler: (([CPListItem]) -> Void)?
        lock.lock()
        handler = completion
        completion = nil
        lock.unlock()
        handler?(items)
    }

    deinit {
        let handler: (([CPListItem]) -> Void)?
        lock.lock()
        handler = completion
        completion = nil
        lock.unlock()
        if let handler {
            DispatchQueue.main.async { handler([]) }
        }
    }
}

/// Pages search results locally when the car's driving row limit is smaller
/// than the captured result list.
@MainActor
private final class CarPlaySearchResultsPager {
    private weak var template: CPListTemplate?
    private weak var controller: CarPlayController?
    private let expectedScope: AccountScope?
    private let expectedGeneration: Int
    private let rows: [CarPlayBookRow]

    init(
        template: CPListTemplate,
        rows: [CarPlayBookRow],
        controller: CarPlayController,
        expectedScope: AccountScope?,
        expectedGeneration: Int
    ) {
        self.template = template
        self.rows = rows
        self.controller = controller
        self.expectedScope = expectedScope
        self.expectedGeneration = expectedGeneration
        template.userInfo = self
    }

    func show(offset: Int) {
        guard let template, let controller,
              controller.isActiveScope(expectedScope, generation: expectedGeneration) else { return }
        let window = CarPlayLibraryModel.window(
            count: rows.count,
            offset: offset,
            maximumItemCount: CPListTemplate.maximumItemCount
        )
        var items = rows[window.range].map(controller.bookItem)
        if let next = window.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                self?.show(offset: next)
                completion()
            })
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }
}

extension CarPlaySearch: CPSearchTemplateDelegate {
    nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        updatedSearchText searchText: String,
        completionHandler: @escaping ([CPListItem]) -> Void
    ) {
        MainActor.assumeIsolated { search(searchText, completion: completionHandler) }
    }

    nonisolated func searchTemplate(
        _ searchTemplate: CPSearchTemplate,
        selectedResult item: CPListItem,
        completionHandler: @escaping () -> Void
    ) {
        MainActor.assumeIsolated {
            if let failedQuery = item.userInfo as? APIv2CatalogQuery {
                retry(failedQuery)
                return completionHandler()
            }
            guard let row = item.userInfo as? CarPlayBookRow, let controller else { return completionHandler() }
            controller.showBook(
                row,
                expectedScope: expectedScope,
                expectedGeneration: expectedGeneration,
                completion: completionHandler
            )
        }
    }

    nonisolated func searchTemplateSearchButtonPressed(_ searchTemplate: CPSearchTemplate) {
        MainActor.assumeIsolated { showResultsList() }
    }
}
#endif
