import Foundation
import Observation
import SwiftUI

/// Settings' list of the titles the acting profile marked Not interested,
/// read a page at a time from `/api/v2/not-interested`, newest mark first.
///
/// Show in Recommendations clears a mark through `NotInterestedSync`, the
/// path a card or title page uses, so Home and For You follow it the same
/// way. Marks changed elsewhere arrive through `markChanged` (this app) and
/// `refresh` (another client, from the realtime socket).
@Observable
@MainActor
final class NotInterestedListModel {
    enum Phase: Equatable {
        case loading
        case loaded
        /// The first page failed and nothing is shown.
        case failed
    }

    struct Dependencies {
        var page: @MainActor (_ cursor: String?) async throws -> NotInterestedPage
        var clear: @MainActor (_ contentId: String) async -> PersonalStateOutcome

        static var live: Dependencies {
            Dependencies(
                page: { try await SiloAPI.shared.notInterestedPage(cursor: $0) },
                clear: { await NotInterestedSync.set(contentId: $0, to: false) }
            )
        }
    }

    private(set) var phase: Phase = .loading
    private(set) var items: [BrowseItem] = []
    private(set) var nextCursor: String?
    private(set) var isLoadingMore = false
    private(set) var loadMoreFailed = false
    /// Titles whose Show in Recommendations is in flight.
    private(set) var restoring: Set<String> = []
    /// The title whose last Show in Recommendations failed outright.
    private(set) var restoreFailedId: String?
    /// A held change, or a failure that needs an update first; the screen
    /// presents it with `personalStateNoticeAlert`.
    var notice: PersonalStateNotice?

    var hasMore: Bool { nextCursor != nil }

    /// Bumped by every read that replaces the list, so an older read or a
    /// page fetched before it lands nowhere.
    private var generation = 0
    /// A reload is reading. Paging waits for it: the cursor it would use
    /// belongs to the list the reload replaces.
    private var isReloading = false
    /// Paging was asked for during a reload; it runs once the reload lands.
    private var loadMorePending = false
    /// Numbers every page read in the order it started.
    private var readCount = 0
    /// Titles cleared here, each with the number of the last read that
    /// started before the clear. Such a read may still list the title, so
    /// its page drops it; reads that start later are the server's answer.
    private var clearedBeforeRead: [String: Int] = [:]
    private let dependencies: Dependencies

    /// The most pages a refresh reads to cover what was already shown.
    static let refreshPageBudget = 20

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
    }

    /// The first read when the screen appears; later appearances refresh.
    func loadIfNeeded() async {
        if phase == .loaded {
            await refresh()
        } else {
            await reload(keeping: 0)
        }
    }

    /// The initial load failed: try it again.
    func retry() async {
        await reload(keeping: 0)
    }

    /// Re-reads the list from the start, through at least as many titles as
    /// were showing, so a change elsewhere doesn't drop the pages already
    /// loaded. A failed refresh keeps the rows on screen.
    func refresh() async {
        await reload(keeping: items.count)
    }

    func loadMore() async {
        if isReloading {
            loadMorePending = true
            return
        }
        guard phase == .loaded, let cursor = nextCursor, !isLoadingMore else { return }
        let gen = generation
        isLoadingMore = true
        loadMoreFailed = false
        do {
            let page = try await readPage(cursor)
            guard gen == generation else { return }
            isLoadingMore = false
            items = Self.appending(page.items, to: items)
            nextCursor = page.nextCursor
        } catch {
            guard gen == generation else { return }
            isLoadingMore = false
            loadMoreFailed = !Self.isCancellation(error)
        }
    }

    /// Clears the mark. The row leaves as soon as the server applies it.
    func restore(_ item: BrowseItem) async {
        let id = item.contentId
        guard !restoring.contains(id) else { return }
        restoring.insert(id)
        if restoreFailedId == id { restoreFailedId = nil }
        let outcome = await dependencies.clear(id)
        restoring.remove(id)
        switch outcome {
        case .applied:
            cleared(contentId: id)
        case .failed(nil):
            restoreFailedId = id
        case .failed, .held:
            notice = PersonalStateNotice(outcome)
        case .skipped:
            break
        }
    }

    /// A mark or clear this app applied elsewhere (a card or title page). A
    /// clear only drops the row; a new mark needs the server's card for it.
    func markChanged(contentId: String, marked: Bool) async {
        if marked {
            clearedBeforeRead[contentId] = nil
            guard !items.contains(where: { $0.contentId == contentId }) else { return }
            await refresh()
        } else {
            cleared(contentId: contentId)
        }
    }

    /// The server confirmed the clear: drop the row, and keep any read that
    /// was already under way from bringing it back.
    private func cleared(contentId: String) {
        clearedBeforeRead[contentId] = readCount
        remove(contentId: contentId)
    }

    /// One page, without the titles cleared after the read started.
    private func readPage(_ cursor: String?) async throws -> NotInterestedPage {
        readCount += 1
        let seq = readCount
        let page = try await dependencies.page(cursor)
        let items = page.items.filter { clearedBeforeRead[$0.contentId].map { seq > $0 } ?? true }
        return NotInterestedPage(items: items, nextCursor: page.nextCursor)
    }

    private func remove(contentId: String) {
        items.removeAll { $0.contentId == contentId }
        if restoreFailedId == contentId { restoreFailedId = nil }
    }

    private func reload(keeping shown: Int) async {
        generation &+= 1
        let gen = generation
        isReloading = true
        isLoadingMore = false
        loadMoreFailed = false
        if phase != .loaded { phase = .loading }
        // The number of this reload's first page read.
        let firstSeq = readCount + 1
        do {
            var loaded: [BrowseItem] = []
            var cursor: String?
            var pages = 0
            repeat {
                let page = try await readPage(cursor)
                guard gen == generation else { return }
                loaded = Self.appending(page.items, to: loaded)
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil && loaded.count < shown && pages < Self.refreshPageBudget
            items = loaded
            nextCursor = cursor
            phase = .loaded
            if let failed = restoreFailedId, !loaded.contains(where: { $0.contentId == failed }) {
                restoreFailedId = nil
            }
            // Every older read is now discarded, so a clear made before this
            // reload started has nothing left to guard against.
            clearedBeforeRead = clearedBeforeRead.filter { $0.value >= firstSeq }
        } catch {
            guard gen == generation else { return }
            // A refresh that fails keeps what the last read showed.
            if phase != .loaded, !Self.isCancellation(error) { phase = .failed }
        }
        isReloading = false
        if loadMorePending {
            loadMorePending = false
            await loadMore()
        }
    }

    /// Pages can repeat a title when a mark moves between reads; keep its
    /// first place.
    private static func appending(_ page: [BrowseItem], to items: [BrowseItem]) -> [BrowseItem] {
        var seen = Set(items.map(\.contentId))
        return items + page.filter { seen.insert($0.contentId).inserted }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

extension BrowseItem {
    /// "2019 · Movie": the year when known, then the kind.
    var notInterestedSubtitle: String {
        var parts: [String] = []
        if let year, year > 0 { parts.append(LocaleFormat.integer(year)) }
        parts.append(AppLanguage.string(
            SiloMediaType.isSeries(type) ? .settingsNotInterestedSeries : .settingsNotInterestedMovie
        ))
        return parts.joined(separator: " · ")
    }
}

/// A Settings › Not Interested row's poster, or the kind's artwork without one.
struct NotInterestedPoster: View {
    let item: BrowseItem
    let size: CGSize
    let cornerRadius: CGFloat

    var body: some View {
        Group {
            if let url = item.posterUrl {
                AsyncImageView(
                    url: url,
                    thumbhash: item.posterThumbhash,
                    targetSize: size,
                    placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
                )
            } else {
                DefaultArtwork(symbol: ArtworkPlaceholderSymbol.forMediaType(item.type))
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityHidden(true)
    }
}
