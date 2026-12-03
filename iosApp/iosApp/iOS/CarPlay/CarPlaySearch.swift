#if os(iOS)
import CarPlay

/// Search for audio apps, which CarPlay allows from iOS 27. It searches the
/// current audiobook library as the phone's search does and plays the book
/// chosen. Cars can turn the keyboard off while driving, so it is an extra
/// way in beside the Library lists, never the only one.
@MainActor
final class CarPlaySearch: NSObject {
    let template = CPSearchTemplate()
    private weak var controller: CarPlayController?
    private let libraryId: Int?
    private var searchTask: Task<Void, Never>?
    /// The completion of the search in flight. A newer search answers it
    /// (empty) before starting, so results always arrive in typing order.
    private var pendingCompletion: (([CPListItem]) -> Void)?
    /// The latest results, for the keyboard's Search button.
    private var results: [CarPlayBookRow] = []

    /// How long typing must pause before a search goes out.
    private static let debounce: Duration = .milliseconds(300)

    init(libraryId: Int?, controller: CarPlayController) {
        self.libraryId = libraryId
        self.controller = controller
        super.init()
        template.delegate = self
    }

    private func search(_ text: String, completion: @escaping ([CPListItem]) -> Void) {
        searchTask?.cancel()
        pendingCompletion?([])
        pendingCompletion = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = []
            return completion([])
        }
        pendingCompletion = completion
        var query = APIv2CatalogQuery.search(trimmed, type: nil, limit: max(1, min(50, CPListTemplate.maximumItemCount)))
        query.libraryId = libraryId.map(String.init)
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            let page = try? await SiloAPI.shared.catalogPage(query)
            guard let self, !Task.isCancelled, let completion = self.pendingCompletion else { return }
            self.pendingCompletion = nil
            self.results = CarPlayLibraryModel.libraryRows(
                page?.response.items ?? [],
                libraryId: self.libraryId,
                locale: AppLanguage.formattingLocale
            )
            completion(self.results.map(self.resultItem))
        }
    }

    /// A result row. Its book travels with the row, so a tap plays it even
    /// when a newer search has replaced the results since.
    private func resultItem(_ row: CarPlayBookRow) -> CPListItem {
        let item = CPListItem(text: row.title, detailText: row.detail)
        item.userInfo = SearchResult(row: row)
        if let progress = row.progress { item.playbackProgress = CGFloat(progress) }
        controller?.loadArtwork(row.artworkURL, into: item)
        return item
    }

    /// The keyboard's Search button: the results as a list, the way Apple
    /// asks for, which also stays readable once the car hides the keyboard.
    private func showResultsList() {
        guard let controller, !results.isEmpty else { return }
        let list = CPListTemplate(title: AppLanguage.string(.tabSearch), sections: [])
        CarPlayTemplates.show(
            [CPListSection(items: results.map(controller.bookItem))],
            in: list,
            emptyTitle: AppLanguage.string(.rowPageEmpty)
        )
        CarPlayTemplates.push(list, on: controller.interfaceController)
    }
}

/// Boxes a result's book for `CPListItem.userInfo`.
private final class SearchResult {
    let row: CarPlayBookRow
    init(row: CarPlayBookRow) { self.row = row }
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
            guard let row = (item.userInfo as? SearchResult)?.row, let controller else { return completionHandler() }
            controller.play(row, completion: completionHandler)
        }
    }

    nonisolated func searchTemplateSearchButtonPressed(_ searchTemplate: CPSearchTemplate) {
        MainActor.assumeIsolated { showResultsList() }
    }
}
#endif
