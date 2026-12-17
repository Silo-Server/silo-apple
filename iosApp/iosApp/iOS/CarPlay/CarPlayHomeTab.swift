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
    private var loadedLibraryId: Int?
    private var task: Task<Void, Never>?
    private var loadGeneration = 0
    private var coverTasks: [Task<Void, Never>] = []
    private(set) var loadedAt: Date?

    /// Covers per strip (capped to CarPlay's grid-image limit), and books per
    /// row on a car without strips.
    private static var shelfLimit: Int { min(10, Int(CPMaximumNumberOfGridImages)) }
    private static let listRowsPerShelf = 4

    init(controller: CarPlayController) {
        self.controller = controller
        template = CarPlayController.tabTemplate(title: AppLanguage.string(.tabHome), systemImage: "house.fill")
    }

    /// Cancels any in-flight Home load and marks the currently rendered
    /// sections stale so the next visit or reload refreshes from the server.
    func invalidate() {
        loadGeneration += 1
        task?.cancel()
        task = nil
        cancelCoverTasks()
        loadedAt = nil
    }

    private func cancelCoverTasks() {
        coverTasks.forEach { $0.cancel() }
        coverTasks = []
    }

    /// Reads `library`'s rows and shows them. With no audiobook library the
    /// Resume row (if any) is all there is.
    func load(_ library: Library?) {
        task?.cancel()
        cancelCoverTasks()
        loadGeneration += 1
        let generation = loadGeneration
        if library?.id != loadedLibraryId {
            loadedAt = nil
        }
        if loadedAt == nil { CarPlayTemplates.showLoading(template) }
        let expectedScope = controller?.activeScope
        let expectedGeneration = controller?.activeScopeGeneration ?? 0
        task = Task { [weak self] in
            guard let self else { return }
            var sections: [ResolvedSection] = []
            if let library {
                do {
                    let read = try await StartupContentPrefetcher.fetchLibrarySectionsRead(libraryId: library.id)
                    guard !Task.isCancelled,
                          self.loadGeneration == generation,
                          await SiloAPI.shared.isCurrentOwner(read.auth),
                          self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                        return
                    }
                    sections = read.sections
                } catch {
                    guard !Task.isCancelled,
                          self.loadGeneration == generation,
                          !CarPlayTemplates.isStaleOwnerError(error),
                          self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                        return
                    }
                    self.showUnreachable { [weak self] in
                        guard let self else { return }
                        CarPlayTemplates.showLoading(self.template)
                        self.load(library)
                    }
                    return
                }
            }
            guard !Task.isCancelled,
                  self.loadGeneration == generation,
                  self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
            self.render(sections: sections, library: library)
        }
    }

    /// The server did not answer: a downloaded last-played book can still play
    /// immediately, and Retry reads the rows (or libraries) again.
    func showUnreachable(retry: @escaping @MainActor () -> Void) {
        loadGeneration += 1
        task?.cancel()
        task = nil
        cancelCoverTasks()
        loadedAt = nil
        guard let controller else { return }
        let lastPlayed = LastPlayedAudiobookStore.book(for: HTTPRequestIdentity.activeProfile())
        let downloadableRecord = lastPlayed.flatMap { book in
            DownloadManager.shared.record(forContentId: book.contentId)
        }.flatMap { record in
            record.isAudiobook && record.isPlayableOffline ? record : nil
        }
        let resume = downloadableRecord.flatMap { record in
            CarPlayLibraryModel.resume(
                lastPlayed,
                listingInProgress: false,
                posterURL: DownloadManager.shared.posterImageURL(for: record)
            )
        }
        CarPlayTemplates.showFailure(template, retry: retry)
        if let resume, let retrySection = template.sections.first {
            template.updateSections([
                CPListSection(items: [controller.bookItem(resume)], header: AppLanguage.string(.detailResume), sectionIndexTitle: nil),
                retrySection,
            ])
        }
    }

    private func render(sections: [ResolvedSection], library: Library?) {
        guard let controller else { return }
        let expectedScope = controller.activeScope
        let expectedGeneration = controller.activeScopeGeneration
        cancelCoverTasks()
        let locale = AppLanguage.formattingLocale
        let lastPlayed = LastPlayedAudiobookStore.book(for: HTTPRequestIdentity.activeProfile())
        let localResumePoster = lastPlayed
            .flatMap { DownloadManager.shared.record(forContentId: $0.contentId) }
            .flatMap { DownloadManager.shared.posterImageURL(for: $0) }
        let resume = CarPlayLibraryModel.resume(
            lastPlayed,
            listingInProgress: CarPlayLibraryModel.listsInProgress(sections),
            posterURL: localResumePoster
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
                let needsMore = shelf.books.count > Self.listRowsPerShelf || shelf.books.count > room
                let bookCount = needsMore && room > 1
                    ? min(Self.listRowsPerShelf, room - 1)
                    : min(Self.listRowsPerShelf, room)
                var items = Array(shelf.books.prefix(bookCount)).map(controller.bookItem)
                if needsMore && room > 1 {
                    items.append(CarPlayTemplates.moreItem { [weak self] completion in
                        if let self,
                           self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true {
                            self.openShelf(shelf, library: library)
                        }
                        completion()
                    })
                }
                listSections.append(CPListSection(items: items, header: shelf.title, sectionIndexTitle: nil))
                room -= items.count
            }
        }
        CarPlayTemplates.show(listSections, in: template, emptyTitle: library == nil
            ? AppLanguage.string(.libraryNoLibrariesOfTypeAudiobooks)
            : AppLanguage.string(.rowPageEmpty))
        loadedLibraryId = library?.id
        loadedAt = .now
    }

    /// A strip of covers with titles; the progress of a book in progress
    /// shows as the time left beneath it.
    @available(iOS 26.0, *)
    private func strip(_ shelf: CarPlayHomeShelf, library: Library?) -> CPListImageRowItem {
        let expectedScope = controller?.activeScope
        let expectedGeneration = controller?.activeScopeGeneration ?? 0
        let placeholder = UIImage(systemName: "book.closed.fill") ?? UIImage()
        let elements = shelf.books.map { book in
            CPListImageRowItemRowElement(image: placeholder, title: book.title, subtitle: shelf.isListening ? book.detail : nil)
        }
        let item = CPListImageRowItem(text: shelf.title, elements: elements, allowsMultipleLines: false)
        item.listImageRowHandler = { [weak self] item, index, completion in
            MainActor.assumeIsolated {
                guard let self, let controller = self.controller, shelf.books.indices.contains(index) else {
                    return completion()
                }
                controller.play(
                    shelf.books[index],
                    selection: .cover(item, index),
                    expectedScope: expectedScope,
                    expectedGeneration: expectedGeneration,
                    completion: completion
                )
            }
        }
        item.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                guard let self,
                      self.controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
                    return
                }
                self.openShelf(shelf, library: library)
            }
            completion()
        }
        loadCovers(shelf.books, into: item)
        return item
    }

    /// Fills a strip's covers progressively as each download completes so one
    /// slow cover never holds back the rest of the strip.
    @available(iOS 26.0, *)
    private func loadCovers(_ books: [CarPlayBookRow], into item: CPListImageRowItem) {
        guard let scale = controller?.displayScale else { return }
        let size = CPListImageRowItemRowElement.maximumImageSize
        let task = Task { [weak item] in
            await withTaskGroup(of: (Int, UIImage?).self) { group in
                for (index, book) in books.enumerated() {
                    guard let url = book.artworkURL,
                          let request = PosterImageCache.displayRequest(url: url, pointSize: size, scale: scale) else { continue }
                    group.addTask { (index, try? await ImagePipeline.shared.image(for: request)) }
                }
                for await (index, image) in group {
                    guard !Task.isCancelled, let item else { break }
                    guard let image else { continue }
                    let elements = item.elements
                    guard elements.indices.contains(index) else { continue }
                    elements[index].image = image
                    item.elements = elements
                }
            }
        }
        coverTasks.append(task)
    }

    /// The whole row, as the server orders it.
    private func openShelf(_ shelf: CarPlayHomeShelf, library: Library?) {
        guard let controller, let library else { return }
        let template = CPListTemplate(title: shelf.title, sections: [])
        CarPlayTemplates.showLoading(template)
        guard CarPlayTemplates.push(template, on: controller.interfaceController) else { return }
        let query = APIv2CatalogQuery.sectionItems(
            SectionCatalogTarget(scope: .library(library.id), sectionId: shelf.sectionId, title: shelf.title),
            limit: CarPlayBookPager.pageSize
        )
        CarPlayBookPager(template: template, query: query, libraryId: library.id, controller: controller).loadFirstPage()
    }
}
#endif
