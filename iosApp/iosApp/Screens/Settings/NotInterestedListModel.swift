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
        /// `sender` tags the app-wide broadcast of an applied clear.
        var clear: @MainActor (_ contentId: String, _ sender: AnyObject) async -> PersonalStateOutcome

        static var live: Dependencies {
            Dependencies(
                page: { try await SiloAPI.shared.notInterestedPage(cursor: $0) },
                clear: { await NotInterestedSync.set(contentId: $0, to: false, sender: $1) }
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
    /// Titles in `restoring` whose clear the socket already reported.
    private var clearReportedDuringRestore: Set<String> = []
    /// The title whose last Show in Recommendations failed outright.
    private(set) var restoreFailedId: String?
    /// A held change, or a failure that needs an update first; the screen
    /// presents it with `personalStateNoticeAlert`.
    var notice: PersonalStateNotice?

    // A rejected cursor cannot be sent again. Keep Retry available even
    // if the first page of the replacement list also fails.
    private var needsRestart = false
    var hasMore: Bool { nextCursor != nil || needsRestart }

    /// Bumped by every read that replaces the list, so an older read or a
    /// page fetched before it lands nowhere.
    private var generation = 0
    /// A reload is reading. Paging waits for it: the cursor it would use
    /// belongs to the list the reload replaces.
    private var isReloading = false
    private var refreshPending = false
    @ObservationIgnored private var scheduledRefresh: Task<Void, Never>?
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
        // A returning pane must not queue its load on the cancelled task
        // from its previous appearance.
        await reload(keeping: items.count)
    }

    /// The initial load failed: try it again.
    func retry() async {
        await reload(keeping: 0)
    }

    /// Re-reads the list from the start, through at least as many titles as
    /// were showing, so a change elsewhere doesn't drop the pages already
    /// loaded. A failed refresh keeps the rows on screen.
    func refresh() async {
        // Let an in-flight snapshot publish even during a burst of events.
        // Remember one follow-up and give queued paging the first turn.
        guard !isReloading else {
            refreshPending = true
            return
        }
        await reload(keeping: items.count)
    }

    /// Coalesce socket events and foreground transitions. A clear may have
    /// arrived after a newer snapshot, so reconcile it like a mark.
    func scheduleRefresh() {
        guard scheduledRefresh == nil else { return }
        scheduledRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            self?.scheduledRefresh = nil
            await self?.refresh()
        }
    }

    /// The pane went away; its next appearance reloads anyway.
    func cancelScheduledRefresh() {
        scheduledRefresh?.cancel()
        scheduledRefresh = nil
        refreshPending = false
    }

    func loadMore() async {
        if isReloading {
            loadMorePending = true
            return
        }
        guard phase == .loaded, !isLoadingMore else { return }
        if needsRestart {
            // Include the next visible row in this bounded retry.
            await reload(keeping: items.count + 1)
            return
        }
        guard var cursor = nextCursor else { return }
        let gen = generation
        isLoadingMore = true
        loadMoreFailed = false
        do {
            // The server leaves out titles the viewer can't see, so a page can
            // add no row and still continue. Nothing new appears on screen to
            // ask for the next one, so keep reading until a row arrives.
            var pages = 0
            var added = false
            repeat {
                let page = try await readPage(cursor)
                guard gen == generation else { return }
                let before = items.count
                items = Self.appending(page.items, to: items)
                nextCursor = page.nextCursor
                added = items.count > before
                pages += 1
                guard let next = page.nextCursor else { break }
                cursor = next
            } while !added && pages < Self.refreshPageBudget
            isLoadingMore = false
            // Still nothing to show after a full batch: offer Retry, which
            // reads on from here, rather than a footer nothing will ask again.
            loadMoreFailed = !added && hasMore
        } catch {
            guard gen == generation else { return }
            isLoadingMore = false
            if case APIv2Error.problem(let problem) = error, problem.identifier == "invalid_cursor" {
                nextCursor = nil
                needsRestart = true
            }
            loadMoreFailed = !Self.isCancellation(error)
        }
    }

    /// Clears the mark. The row leaves as soon as the server applies it.
    func restore(_ item: BrowseItem) async {
        let id = item.contentId
        guard !restoring.contains(id) else { return }
        restoring.insert(id)
        if restoreFailedId == id { restoreFailedId = nil }
        let outcome = await dependencies.clear(id, self)
        restoring.remove(id)
        let reported = clearReportedDuringRestore.remove(id) != nil
        switch outcome {
        case .applied:
            // The socket's report of this clear already dropped the row at
            // the right point; a row back since then came from a later read,
            // so the title was marked again after the clear.
            if !reported { cleared(contentId: id) }
            await continueIfEmptied()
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
            guard needsRead(forMarkOf: contentId) else { return }
            // A confirmed local mark supersedes a read that may omit it.
            await reload(keeping: items.count)
        } else {
            cleared(contentId: contentId)
            await continueIfEmptied()
        }
    }

    /// Whether a new mark of `contentId` needs the list read again: the list
    /// lacks the title, or a reload under way may have read the server before
    /// the mark and would replace the rows with an answer that lacks it.
    func needsRead(forMarkOf contentId: String) -> Bool {
        isReloading || !items.contains { $0.contentId == contentId }
    }

    /// A clear from the realtime socket. The row leaves before this returns,
    /// so a mark of the same title that arrives next finds it gone and reads
    /// the list again. The server also reports this list's own Show in
    /// Recommendations here, usually before it answers; that answer settles
    /// the row, so only another client's clear needs a reconciling read.
    func clearedElsewhere(contentId: String) {
        let ownRestore = restoring.contains(contentId)
        if ownRestore { clearReportedDuringRestore.insert(contentId) }
        let needsReconcile = !ownRestore
            && (isReloading || isLoadingMore || items.contains { $0.contentId == contentId })
        cleared(contentId: contentId)
        if needsReconcile { scheduleRefresh() }
        Task { await continueIfEmptied() }
    }

    /// The last row on screen left while more pages remain: no row is left
    /// to ask for the next page, so read it now.
    private func continueIfEmptied() async {
        guard phase == .loaded, items.isEmpty, hasMore, !loadMoreFailed else { return }
        await loadMore()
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
        refreshPending = false
        isReloading = true
        generation &+= 1
        let gen = generation
        // A page read in flight is discarded with the list it extends; read
        // it again once this reload lands, or the footer that asked for it,
        // already on screen, never asks again.
        if isLoadingMore { loadMorePending = true }
        isLoadingMore = false
        if phase != .loaded { phase = .loading }
        // The number of this reload's first page read.
        let firstSeq = readCount + 1
        do {
            var loaded: [BrowseItem] = []
            // The number of the read that brought each title.
            var readOf: [String: Int] = [:]
            var cursor: String?
            var pages = 0
            repeat {
                let seq = readCount + 1
                let page = try await readPage(cursor)
                guard gen == generation else { return }
                loaded = Self.appending(page.items, to: loaded)
                for item in page.items where readOf[item.contentId] == nil { readOf[item.contentId] = seq }
                // A clear that landed while this page was reading came after
                // the earlier pages answered, so they may still list the
                // title. Drop it before counting, so the read still covers
                // as many titles as were shown.
                loaded.removeAll { item in
                    guard let clearedAt = clearedBeforeRead[item.contentId],
                          let read = readOf[item.contentId], read <= clearedAt else { return false }
                    readOf[item.contentId] = nil
                    return true
                }
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil && loaded.count < shown && pages < Self.refreshPageBudget
            // The same last row may still hold focus, so it won't trigger
            // prefetch again. A new last row and cursor can page normally.
            let keepRetry = loadMoreFailed && (cursor == nextCursor || loaded.last?.contentId == items.last?.contentId)
            needsRestart = false
            let exhaustedEmptyBatch = loaded.isEmpty && pages == Self.refreshPageBudget
            items = loaded
            nextCursor = cursor
            loadMoreFailed = hasMore && (keepRetry || exhaustedEmptyBatch)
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
        // A cancelled reload belongs to a pane that went away. Queued paging
        // would fail at once in this task; the next reload runs it instead.
        guard !Task.isCancelled else { return }
        if loadMorePending {
            loadMorePending = false
            await loadMore()
        }
        if gen == generation, refreshPending { scheduleRefresh() }
    }

    /// Pages can repeat a title when a mark moves between reads; keep its
    /// first place.
    private static func appending(_ page: [BrowseItem], to items: [BrowseItem]) -> [BrowseItem] {
        var seen = Set(items.map(\.contentId))
        return items + page.filter { seen.insert($0.contentId).inserted }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        switch error {
        case is CancellationError:
            return true
        case let urlError as URLError:
            return urlError.code == .cancelled
        // The client wraps a cancelled transfer.
        case HTTPError.network(let underlying as URLError, _):
            return underlying.code == .cancelled
        default:
            return false
        }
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
