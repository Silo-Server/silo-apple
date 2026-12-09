#if os(iOS)
import CarPlay

/// An A–Z list inside one template: first the letters (runs of letters when
/// the car shows fewer rows than there are letters), then a chosen letter's
/// entries in place, behind a row back to the letters. A letter with more
/// entries than fit pages forward with "More". Choosing a letter never
/// pushes a screen, which keeps an author's or a series' books, Now Playing
/// and Chapters within CarPlay's limit of five screens.
@MainActor
final class CarPlayLetterBrowser {
    /// One displayed row paired with the raw offset immediately after it, so
    /// re-clamping for a smaller driving limit or skipping filtered items
    /// never loses or repeats rows on "More".
    struct Entry {
        let id: String?
        let item: CPListItem
        let nextOffset: Int

        init(id: String? = nil, item: CPListItem, nextOffset: Int) {
            self.id = id
            self.item = item
            self.nextOffset = nextOffset
        }
    }

    /// One window of a letter group's entries.
    struct Page {
        let entries: [Entry]
        let nextOffset: Int
        let hasMore: Bool
    }

    /// Reads `limit` entries of `group` starting `offset` entries in, skipping
    /// any IDs already displayed in earlier pages of the same group; nil when
    /// the read failed.
    typealias Loader = (
        _ group: CarPlayLetterGroup,
        _ offset: Int,
        _ limit: Int,
        _ displayedIds: Set<String>
    ) async -> Page?

    private weak var template: CPListTemplate?
    private weak var controller: CarPlayController?
    private let expectedScope: AccountScope?
    private let expectedGeneration: Int
    private let rawLetters: [(letter: String, count: Int, position: Int?)]
    private let load: Loader
    private var displayedIds: Set<String> = []
    private var task: Task<Void, Never>?

    init(
        template: CPListTemplate,
        letters: [(letter: String, count: Int, position: Int?)],
        controller: CarPlayController,
        load: @escaping Loader
    ) {
        self.template = template
        self.controller = controller
        self.expectedScope = controller.activeScope
        self.expectedGeneration = controller.activeScopeGeneration
        self.rawLetters = letters
        self.load = load
        // The template keeps its browser while it is on screen.
        template.userInfo = self
    }

    func showLetters() {
        task?.cancel()
        displayedIds = []
        guard let template,
              controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else { return }
        let groups = CarPlayLibraryModel.letterGroups(rawLetters, maximumRows: CPListTemplate.maximumItemCount)
        let items = groups.map { group in
            let item = CPListItem(text: group.label, detailText: LocaleFormat.groupedCount(group.count))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return completion() }
                    self.open(group, offset: 0, completion: completion)
                }
            }
            return item
        }
        CarPlayTemplates.show([CPListSection(items: items)], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
    }

    private func open(_ group: CarPlayLetterGroup, offset: Int, completion: @escaping () -> Void) {
        task?.cancel()
        guard controller?.isActiveScope(expectedScope, generation: expectedGeneration) == true else {
            return completion()
        }
        if offset == 0 {
            displayedIds = []
        }
        let seen = displayedIds
        let limit = Self.windowSize
        task = Task { [weak self, load] in
            let page = await load(group, offset, limit, seen)
            guard let self,
                  !Task.isCancelled,
                  self.controller?.isActiveScope(self.expectedScope, generation: self.expectedGeneration) == true else {
                return completion()
            }
            guard let page else {
                self.showFailure(for: group, offset: offset)
                return completion()
            }
            self.render(group, page: page, requestOffset: offset)
            completion()
        }
    }

    private func showFailure(for group: CarPlayLetterGroup, offset: Int) {
        guard let template else { return }
        let back = lettersItem()
        let retry = CPListItem(
            text: AppLanguage.string(.commonRetry),
            detailText: AppLanguage.string(.settingsProfilePrefsUnreachable),
            image: UIImage(systemName: "arrow.clockwise")
        )
        retry.handler = { [weak self, weak template] _, completion in
            MainActor.assumeIsolated {
                guard let self else { return completion() }
                if let template { CarPlayTemplates.showLoading(template) }
                self.open(group, offset: offset, completion: completion)
            }
        }
        CarPlayTemplates.show(
            [CPListSection(items: [back, retry], header: group.label, sectionIndexTitle: nil)],
            in: template,
            emptyTitle: AppLanguage.string(.settingsProfilePrefsUnreachable)
        )
    }

    private func render(_ group: CarPlayLetterGroup, page: Page, requestOffset: Int) {
        guard let template else { return }
        let visibleLimit = Self.windowSize
        let shown = Array(page.entries.prefix(visibleLimit))
        for entry in shown {
            if let id = entry.id { displayedIds.insert(id) }
        }
        let truncated = shown.count < page.entries.count
        let hasMore = page.hasMore || truncated
        let nextOffset = truncated ? (shown.last?.nextOffset ?? requestOffset) : page.nextOffset
        var items = [lettersItem()] + shown.map(\.item)
        if hasMore {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                guard let self else { return completion() }
                self.open(group, offset: nextOffset, completion: completion)
            })
        }
        CarPlayTemplates.show(
            [CPListSection(items: items, header: group.label, sectionIndexTitle: nil)],
            in: template,
            emptyTitle: AppLanguage.string(.rowPageEmpty)
        )
    }

    private func lettersItem() -> CPListItem {
        let letters = CPListItem(
            text: AppLanguage.string(.libraryDirectionAz),
            detailText: nil,
            image: UIImage(systemName: "chevron.backward")
        )
        letters.handler = { [weak self] _, completion in
            MainActor.assumeIsolated { self?.showLetters() }
            completion()
        }
        return letters
    }

    /// Entries per window: the car's limit less the back and "More" rows.
    static var windowSize: Int {
        max(1, min(50, CPListTemplate.maximumItemCount - 2))
    }
}
#endif
