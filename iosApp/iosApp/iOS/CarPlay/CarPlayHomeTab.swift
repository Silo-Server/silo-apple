#if os(iOS)
import CarPlay
import Nuke

/// The Home tab: the current audiobook library's own rows from the server
/// (Continue Listening, Next in Your Series, Recently Added, ...), each a
/// strip of covers from iOS 26 and a short list before. A cover plays its
/// book; the row's title opens the whole row. When the server lists nothing
/// in progress, the book started last comes first under Resume.
@MainActor
final class CarPlayHomeTab {
    let template: CPListTemplate
    private weak var controller: CarPlayController?
    private var library: Library?
    private var task: Task<Void, Never>?
    private(set) var loadedAt: Date?

    /// Covers per strip, and books per row on a car without strips.
    private static let shelfLimit = 10
    private static let listRowsPerShelf = 4

    init(controller: CarPlayController) {
        self.controller = controller
        template = CarPlayController.tabTemplate(title: AppLanguage.string(.tabHome), systemImage: "house.fill")
    }

    /// Reads `library`'s rows and shows them. With no audiobook library the
    /// Resume row (if any) is all there is.
    func load(_ library: Library?) {
        self.library = library
        task?.cancel()
        if loadedAt == nil { CarPlayTemplates.showLoading(template) }
        task = Task { [weak self] in
            guard let self else { return }
            var sections: [ResolvedSection] = []
            if let library {
                guard let read = try? await SiloAPI.shared.librarySections(libraryId: library.id) else {
                    guard !Task.isCancelled else { return }
                    self.showUnreachable(library)
                    return
                }
                sections = read.sections
            }
            guard !Task.isCancelled else { return }
            self.render(sections: sections, library: library)
        }
    }

    /// The server did not answer: the book started last can still play
    /// (from its download, if it has one), and Retry reads the rows again.
    private func showUnreachable(_ library: Library) {
        guard let controller else { return }
        let resume = CarPlayLibraryModel.resume(
            LastPlayedAudiobookStore.book(for: HTTPRequestIdentity.activeProfile()),
            listingInProgress: false
        )
        CarPlayTemplates.showFailure(template) { [weak self] in
            guard let self else { return }
            CarPlayTemplates.showLoading(self.template)
            self.load(library)
        }
        if let resume, let retry = template.sections.first {
            template.updateSections([
                CPListSection(items: [controller.bookItem(resume)], header: AppLanguage.string(.detailResume), sectionIndexTitle: nil),
                retry,
            ])
        }
    }

    private func render(sections: [ResolvedSection], library: Library?) {
        guard let controller else { return }
        let locale = AppLanguage.formattingLocale
        let resume = CarPlayLibraryModel.resume(
            LastPlayedAudiobookStore.book(for: HTTPRequestIdentity.activeProfile()),
            listingInProgress: CarPlayLibraryModel.listsInProgress(sections)
        )
        let shelves = library.map {
            CarPlayLibraryModel.homeShelves(
                sections: sections, libraryId: $0.id, resumedContentId: resume?.contentId,
                shelfLimit: Self.shelfLimit, locale: locale
            )
        } ?? []
        var listSections: [CPListSection] = []
        var room = CPListTemplate.maximumItemCount
        if let resume {
            listSections.append(CPListSection(
                items: [controller.bookItem(resume)],
                header: AppLanguage.string(.detailResume),
                sectionIndexTitle: nil
            ))
            room -= 1
        }
        for shelf in shelves where room > 0 && listSections.count < CPListTemplate.maximumSectionCount {
            if #available(iOS 26.0, *) {
                listSections.append(CPListSection(items: [strip(shelf, library: library)]))
                room -= 1
            } else {
                let rows = Array(shelf.books.prefix(min(Self.listRowsPerShelf, room)))
                listSections.append(CPListSection(items: rows.map(controller.bookItem), header: shelf.title, sectionIndexTitle: nil))
                room -= rows.count
            }
        }
        CarPlayTemplates.show(listSections, in: template, emptyTitle: library == nil
            ? AppLanguage.string(.libraryNoLibrariesOfTypeAudiobooks)
            : AppLanguage.string(.rowPageEmpty))
        loadedAt = .now
    }

    /// A strip of covers with titles; the progress of a book in progress
    /// shows as the time left beneath it.
    @available(iOS 26.0, *)
    private func strip(_ shelf: CarPlayHomeShelf, library: Library?) -> CPListImageRowItem {
        let placeholder = UIImage(systemName: "book.closed.fill") ?? UIImage()
        let elements = shelf.books.map { book in
            CPListImageRowItemRowElement(image: placeholder, title: book.title, subtitle: shelf.isListening ? book.detail : nil)
        }
        let item = CPListImageRowItem(text: shelf.title, elements: elements, allowsMultipleLines: false)
        item.listImageRowHandler = { [weak self] _, index, completion in
            MainActor.assumeIsolated {
                guard let self, let controller = self.controller, shelf.books.indices.contains(index) else {
                    return completion()
                }
                controller.play(shelf.books[index], completion: completion)
            }
        }
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated { self?.openShelf(shelf, library: library) }
            completion()
        }
        loadCovers(shelf.books, into: item)
        return item
    }

    /// Fills a strip's covers as they arrive, then shows them together.
    @available(iOS 26.0, *)
    private func loadCovers(_ books: [CarPlayBookRow], into item: CPListImageRowItem) {
        guard let scale = controller?.displayScale else { return }
        let size = CPListImageRowItemRowElement.maximumImageSize
        Task { [weak item] in
            var images: [Int: UIImage] = [:]
            await withTaskGroup(of: (Int, UIImage?).self) { group in
                for (index, book) in books.enumerated() {
                    guard let url = book.artworkURL,
                          let request = PosterImageCache.displayRequest(url: url, pointSize: size, scale: scale) else { continue }
                    group.addTask { (index, try? await ImagePipeline.shared.image(for: request)) }
                }
                for await (index, image) in group {
                    if let image { images[index] = image }
                }
            }
            guard let item, !images.isEmpty else { return }
            let elements = item.elements
            for (index, image) in images where elements.indices.contains(index) {
                elements[index].image = image
            }
            item.elements = elements
        }
    }

    /// The whole row, as the server orders it.
    private func openShelf(_ shelf: CarPlayHomeShelf, library: Library?) {
        guard let controller, let library else { return }
        let template = CPListTemplate(title: shelf.title, sections: [])
        guard CarPlayTemplates.push(template, on: controller.interfaceController) else { return }
        let query = APIv2CatalogQuery.sectionItems(
            SectionCatalogTarget(scope: .library(library.id), sectionId: shelf.sectionId, title: shelf.title),
            limit: CarPlayBookPager.pageSize
        )
        CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller).loadFirstPage()
    }
}
#endif
