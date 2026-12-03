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
    /// One window of a letter group's entries.
    struct Page {
        let items: [CPListItem]
        let hasMore: Bool
    }

    /// Reads `limit` entries of `group` starting `offset` entries in; nil
    /// when the read failed.
    typealias Loader = (_ group: CarPlayLetterGroup, _ offset: Int, _ limit: Int) async -> Page?

    private weak var template: CPListTemplate?
    private let groups: [CarPlayLetterGroup]
    private let load: Loader
    private var task: Task<Void, Never>?

    init(template: CPListTemplate, groups: [CarPlayLetterGroup], load: @escaping Loader) {
        self.template = template
        self.groups = groups
        self.load = load
        // The template keeps its browser while it is on screen.
        template.userInfo = self
    }

    func showLetters() {
        task?.cancel()
        let items = groups.map { group in
            let item = CPListItem(text: group.label, detailText: LocaleFormat.integer(group.count))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return completion() }
                    self.open(group, offset: 0, completion: completion)
                }
            }
            return item
        }
        template?.updateSections(items.isEmpty ? [] : [CPListSection(items: items)])
    }

    private func open(_ group: CarPlayLetterGroup, offset: Int, completion: @escaping () -> Void) {
        task?.cancel()
        let limit = Self.windowSize
        task = Task { [weak self, load] in
            let page = await load(group, offset, limit)
            guard let self, !Task.isCancelled, let page else { return completion() }
            self.render(group, page: page, nextOffset: offset + page.items.count)
            completion()
        }
    }

    private func render(_ group: CarPlayLetterGroup, page: Page, nextOffset: Int) {
        let letters = CPListItem(
            text: AppLanguage.string(.libraryDirectionAz),
            detailText: nil,
            image: UIImage(systemName: "chevron.backward")
        )
        letters.handler = { [weak self] _, completion in
            MainActor.assumeIsolated { self?.showLetters() }
            completion()
        }
        var items = [letters] + page.items
        if page.hasMore, !page.items.isEmpty {
            let more = CPListItem(text: AppLanguage.string(.detailMore), detailText: nil)
            more.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return completion() }
                    self.open(group, offset: nextOffset, completion: completion)
                }
            }
            items.append(more)
        }
        template?.updateSections([CPListSection(items: items, header: group.label, sectionIndexTitle: nil)])
    }

    /// Entries per window: the car's limit less the back and "More" rows.
    static var windowSize: Int {
        max(1, min(50, CPListTemplate.maximumItemCount - 2))
    }
}
#endif
