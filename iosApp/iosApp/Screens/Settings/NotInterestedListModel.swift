import Accessibility
import Foundation
import Observation

/// Settings' list of the movies and series the profile marked Not
/// interested. It reads the whole list, as Favorites and Watchlist do, and
/// again whenever a mark changes in this app.
@Observable
@MainActor
final class NotInterestedListModel {
    /// Nil until the first read lands.
    private(set) var items: [BrowseItem]?
    /// Why the first read failed. A later read that fails keeps the rows.
    private(set) var error: ErrorState?
    /// Titles whose Show in Recommendations is under way.
    private(set) var restoring: Set<String> = []
    /// The title whose last Show in Recommendations failed; its row says so.
    private(set) var failedId: String?
    /// The title that last left the list, while its toast offers Undo.
    private(set) var undoable: Undoable?
    /// A held change, or a failure that needs an update first.
    var notice: PersonalStateNotice?

    struct Undoable {
        /// Changes with each offer, which restarts the toast.
        let id: Int
        let item: BrowseItem
    }

    /// Counts offers to undo, for `Undoable.id`.
    private var undoOffers = 0

    /// Counts loads, so a reply overtaken by a later load is dropped.
    private var loads = 0

    func load() async {
        loads += 1
        let load = loads
        error = nil
        do {
            try await APIv2PersonalListKind.notInterested.fetchItems(retryIfInvalidated: items == nil) {
                if load == loads { items = $0.items }
            }
        } catch {
            if load == loads, items == nil, !(error is CancellationError) { self.error = ErrorState(error) }
        }
    }

    /// Show in Recommendations. The row leaves once the server confirms.
    func restore(_ item: BrowseItem) async {
        guard restoring.insert(item.contentId).inserted else { return }
        failedId = nil
        let outcome = await NotInterestedSync.set(contentId: item.contentId, to: false)
        restoring.remove(item.contentId)
        switch outcome {
        case .applied:
            items?.removeAll { $0.contentId == item.contentId }
            offerUndo(item)
        case .failed(nil):
            failedId = item.contentId
            AccessibilityNotification.Announcement(AppLanguage.string(.settingsNotInterestedRestoreFailed)).post()
        case .failed, .held: notice = PersonalStateNotice(outcome)
        case .skipped: break
        }
    }

    /// Undo in the toast: marks the title again. It comes back at the top,
    /// where the server lists the newest mark. Returns its ID once it is back.
    func undoRestore() async -> String? {
        guard let item = undoable?.item else { return nil }
        undoable = nil
        let outcome = await NotInterestedSync.set(contentId: item.contentId, to: true)
        guard outcome == .applied else {
            notice = PersonalStateNotice(outcome)
            // The notice asks for another try, so Undo has to be there.
            if case .failed(nil) = outcome { offerUndo(item) }
            return nil
        }
        if items?.contains(where: { $0.contentId == item.contentId }) == false {
            items?.insert(item, at: 0)
        }
        return item.contentId
    }

    private func offerUndo(_ item: BrowseItem) {
        undoOffers += 1
        undoable = Undoable(id: undoOffers, item: item)
    }

    /// The toast timed out or was swiped away.
    func dismissUndo(id: Int) {
        if undoable?.id == id { undoable = nil }
    }

    /// "2019 · Movie", or why the title is still listed after a failure.
    func subtitle(for item: BrowseItem) -> LocalizedStringResource {
        failedId == item.contentId ? .settingsNotInterestedRestoreFailed : .verbatim(item.notInterestedSubtitle)
    }
}

private extension BrowseItem {
    /// "2019 · Movie": the year when known, then the kind.
    var notInterestedSubtitle: String {
        let kind = AppLanguage.string(
            SiloMediaType.isSeries(type) ? .settingsNotInterestedSeries : .settingsNotInterestedMovie
        )
        guard let year, year > 0 else { return kind }
        return "\(LocaleFormat.integer(year)) · \(kind)"
    }
}
