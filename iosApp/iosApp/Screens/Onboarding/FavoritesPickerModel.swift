import Foundation
import Observation
import os

/// What the favorites picker sends, bound to the profile it opened for.
protocol FavoritesPickerAPI: Sendable {
    func tasteSeedItems(cursor: String?, limit: Int) async throws -> TasteSeedPage
    /// Adds the titles to favorites and returns how many the server created.
    func submitTasteSeed(ids: [String]) async throws -> Int
    func removeFavorite(id: String) async throws
    func isFavorite(id: String) async throws -> Bool
    /// A membership read settled `id`: drop any unanswered favorite change
    /// held for it, which would otherwise block every later write to it.
    func releaseHold(id: String) async
    /// Answers the introduction's `favorites` task, where the server keeps tasks.
    func recordFavoritesAnswered() async throws
}

/// The live calls, all under the owner captured when the picker opened, so
/// a profile switch can't move a pick to another profile.
struct LiveFavoritesPickerAPI: FavoritesPickerAPI {
    let owner: CapturedOrdinaryRequestAuth
    let artwork: [String: String]
    let tasks: Bool

    @MainActor
    static func capture() async throws -> LiveFavoritesPickerAPI {
        guard let owner = await TokenStore.shared.captureOrdinaryRequestAuth() else {
            throw HTTPError.requestIdentityChanged
        }
        return LiveFavoritesPickerAPI(owner: owner, artwork: await SiloAPI.shared.artworkQuery(.cards, slotWidthsOnly: true),
                                      tasks: OnboardingFinishSetupStore.shared.tasksAvailable)
    }

    func tasteSeedItems(cursor: String?, limit: Int) async throws -> TasteSeedPage {
        try await SiloAPI.shared.apiV2Client.tasteSeedItems(cursor: cursor, limit: limit, artwork: artwork, auth: owner)
    }

    func submitTasteSeed(ids: [String]) async throws -> Int {
        try await SiloAPI.shared.apiV2Client.submitTasteSeed(ids: ids, auth: owner)
    }

    func removeFavorite(id: String) async throws {
        try await PersonalStateSync.set(.favorite, contentId: id, to: false, owner: owner)
    }

    func isFavorite(id: String) async throws -> Bool {
        try await SiloAPI.shared.apiV2Client.personalMembership(id: id, watchlist: false, auth: owner)
    }

    @MainActor
    func releaseHold(id: String) async {
        if let held = PersonalStateHolds.shared.change(for: .favorite, contentId: id, owner: owner) {
            PersonalStateHolds.shared.discard(held)
        }
    }

    func recordFavoritesAnswered() async throws {
        guard tasks else { return }
        guard await TokenStore.shared.currentOrdinaryRequestAuth(matchingIdentityOf: owner) != nil else {
            throw HTTPError.requestIdentityChanged
        }
        try await SiloAPI.shared.onboardingWriteTask(id: OnboardingTaskID.favorites, state: .answered, surface: nil)
    }
}

/// Pick favorites, ported from the web picker (`TasteSeed.tsx`): a grid of
/// the server's most recognizable titles, at least three picks, optional
/// "Refine" rounds of twelve cards ranked from the picks, then Done.
///
/// Done saves only what the viewer changed: additions in batches through
/// `POST /recommendations/taste-seed`, then removals one at a time. A
/// batch whose answer is lost or short is resolved by reading membership,
/// so a retry never resends titles that were added; a title it can't
/// resolve stays locked until it can. Any addition answers the
/// introduction's `favorites` task.
@MainActor
@Observable
final class FavoritesPickerModel {
    static let minPicks = 3
    static let pageSize = 30
    /// Empty pages followed before the picker settles on its empty state.
    static let maxEmptyReads = 20

    /// An edit the viewer made to a card: whether it is picked now, and
    /// whether the server holds it as a favorite (the baseline).
    struct Edit: Equatable {
        let item: BrowseItem
        var picked: Bool
        var saved: Bool
    }

    enum LoadState: Equatable { case loading, ready, failed }

    private static let logger = Logger(subsystem: "org.siloserver.silo", category: "onboarding")

    private(set) var loadState: LoadState = .loading
    private(set) var isLoadingMore = false
    private(set) var moreFailed = false
    private(set) var isSaving = false
    private(set) var saveError: String?
    private(set) var rounds: [TasteSeedRanking.Round] = []

    /// Every card read so far, and the server's order.
    private var items: [String: BrowseItem] = [:]
    private var serverOrder: [String] = []
    /// The first page that had cards: the grid before any batch is ranked.
    private var firstPage: [String] = []
    private var nextCursor: String?
    private var hasNextPage = true
    /// The grid's cards, in the order shown. Empty means the first page.
    private var browseOrder: [String] = []
    /// The viewer's edits, in click order.
    private var edits: [String: Edit] = [:]
    private var editOrder: [String] = []
    /// Titles whose save couldn't be confirmed and are being, or still
    /// need to be, resolved; they can't be toggled meanwhile.
    private(set) var lockedIds: Set<String> = []

    private var api: (any FavoritesPickerAPI)?
    private let makeAPI: @MainActor () async throws -> any FavoritesPickerAPI

    init(api: (any FavoritesPickerAPI)? = nil) {
        self.api = api
        self.makeAPI = { try await LiveFavoritesPickerAPI.capture() }
    }

    // MARK: Derived state

    /// The cards on the grid: the browse order, or the first page.
    var browsed: [BrowseItem] {
        if !browseOrder.isEmpty { return browseOrder.compactMap { items[$0] } }
        return Array(firstPage.prefix(Self.pageSize).compactMap { items[$0] })
    }

    /// The picks in click order: favorites already on the grid, then the
    /// cards the viewer picked.
    var selected: [BrowseItem] {
        var picks: [BrowseItem] = []
        var seen = Set<String>()
        for item in browsed where item.userState?.isFavorite == true && edits[item.contentId] == nil {
            if seen.insert(item.contentId).inserted { picks.append(item) }
        }
        for id in editOrder {
            guard let edit = edits[id], edit.picked, seen.insert(id).inserted else { continue }
            picks.append(items[id] ?? edit.item)
        }
        return picks
    }

    func isSelected(_ id: String) -> Bool { selected.contains { $0.contentId == id } }

    var isReady: Bool { selected.count >= Self.minPicks }

    var currentRound: TasteSeedRanking.Round? { rounds.last }

    /// The cards to show: the open round's, or the grid.
    var cards: [BrowseItem] {
        if let round = currentRound { return round.ids.compactMap { items[$0] } }
        return browsed
    }

    private func isAvailable(_ item: BrowseItem, shown: Set<String>, picked: Set<String>) -> Bool {
        !picked.contains(item.contentId) && edits[item.contentId] == nil && !lockedIds.contains(item.contentId)
            && !shown.contains(item.contentId) && item.userState?.isFavorite != true
            && item.userState?.notInterested != true
    }

    /// A small library can run out before the last planned round.
    var totalRounds: Int {
        if hasNextPage { return TasteSeedRanking.maxRounds }
        let shown = Set(rounds.flatMap(\.ids))
        let picked = Set(selected.map(\.contentId))
        let left = serverOrder.compactMap { items[$0] }.filter { isAvailable($0, shown: shown, picked: picked) }.count
        let more = (left + TasteSeedRanking.roundSize - 1) / TasteSeedRanking.roundSize
        return min(TasteSeedRanking.maxRounds, rounds.count + more)
    }

    var isLastRound: Bool { currentRound != nil && rounds.count >= totalRounds }
    var canRefine: Bool { isReady && !isSaving && rounds.count < totalRounds }
    var isEmpty: Bool { loadState == .ready && items.isEmpty && !hasNextPage }
    var moreToBrowse: Bool { items.count > browsed.count || hasNextPage }
    var reachedEnd: Bool { loadState == .ready && !items.isEmpty && !moreToBrowse }

    // MARK: Loading

    func load() async {
        loadState = .loading
        do {
            if api == nil { api = try await makeAPI() }
            // A page can hydrate to no cards this profile may see. Keep
            // reading until one shows up or the catalog runs out.
            var reads = 0
            repeat {
                try await readPage()
                reads += 1
            } while items.isEmpty && hasNextPage && reads < Self.maxEmptyReads
            loadState = .ready
        } catch {
            Self.logger.error("Favorites picker load failed: \(String(describing: error), privacy: .public)")
            loadState = .failed
        }
    }

    /// The first read is one grid's worth; later reads two, so the grid has
    /// a batch to choose from without another round trip.
    @discardableResult
    private func readPage() async throws -> [BrowseItem] {
        guard let api, hasNextPage else { return [] }
        let page = try await api.tasteSeedItems(cursor: nextCursor,
                                                limit: nextCursor == nil ? Self.pageSize : 2 * Self.pageSize)
        var fresh: [BrowseItem] = []
        for item in page.items where items[item.contentId] == nil {
            items[item.contentId] = item
            serverOrder.append(item.contentId)
            fresh.append(item)
        }
        if firstPage.isEmpty { firstPage = fresh.map(\.contentId) }
        nextCursor = page.nextCursor
        hasNextPage = page.nextCursor != nil
        return fresh
    }

    /// The grid reached its end: add the next batch, ranked by the picks.
    func browseMore() async {
        guard loadState == .ready, currentRound == nil, !isLoadingMore, !isSaving, moreToBrowse else { return }
        isLoadingMore = true
        moreFailed = false
        defer { isLoadingMore = false }
        let shown = Set(browsed.map(\.contentId))
        var pool = serverOrder.filter { !shown.contains($0) }.compactMap { items[$0] }
        // A page can have too few alternatives once excess anime is set
        // aside. Read at most one extra page, even in an anime-only library.
        for read in 0..<2 where hasNextPage {
            let picks = selected
            let buffered = TasteSeedRanking.pool(pool, picks: picks, size: Self.pageSize).count
            let needChoice = read == 0 && !picks.isEmpty && buffered == pool.count
            if buffered >= Self.pageSize + (needChoice ? 1 : 0) { break }
            do {
                let fresh = try await readPage()
                pool.append(contentsOf: fresh.filter { !shown.contains($0.contentId) })
                if fresh.isEmpty || !hasNextPage { break }
            } catch {
                Self.logger.error("Favorites picker page failed: \(String(describing: error), privacy: .public)")
                moreFailed = true
                return
            }
        }
        let next = TasteSeedRanking.browseBatch(pool, picks: selected, size: Self.pageSize)
        browseOrder = browsed.map(\.contentId) + next.map(\.contentId)
    }

    // MARK: Picking

    func toggle(_ item: BrowseItem) {
        let id = item.contentId
        guard !lockedIds.contains(id), !isSaving else { return }
        let picked = !isSelected(id)
        let existing = edits[id]
        edits[id] = Edit(item: existing?.item ?? items[id] ?? item, picked: picked,
                         saved: existing?.saved ?? (item.userState?.isFavorite == true))
        editOrder.removeAll { $0 == id }
        editOrder.append(id)
        saveError = nil
    }

    /// Opens the next refinement round, reading another page when the
    /// cards read so far can't fill it.
    func refine() async {
        guard canRefine, !isLoadingMore else { return }
        var picks = selected
        var pickedIds = Set(picks.map(\.contentId))
        let onGrid = Set(browsed.map(\.contentId))
        let shown = Set(rounds.flatMap(\.ids))
        var fresh = serverOrder.compactMap { items[$0] }
            .filter { !onGrid.contains($0.contentId) && isAvailable($0, shown: shown, picked: pickedIds) }
        if hasNextPage,
           TasteSeedRanking.pool(fresh, picks: picks, size: TasteSeedRanking.roundSize).count < TasteSeedRanking.roundSize {
            isLoadingMore = true
            moreFailed = false
            defer { isLoadingMore = false }
            do {
                let read = try await readPage()
                fresh.append(contentsOf: read.filter {
                    !onGrid.contains($0.contentId) && isAvailable($0, shown: shown, picked: pickedIds)
                })
            } catch {
                Self.logger.error("Favorites picker round read failed: \(String(describing: error), privacy: .public)")
                moreFailed = true
                return
            }
        }
        // Picks can change during the read: rank with the current ones.
        guard isReady else { return }
        picks = selected
        pickedIds = Set(picks.map(\.contentId))
        var pool = fresh.filter { !pickedIds.contains($0.contentId) }
        if TasteSeedRanking.pool(pool, picks: picks, size: TasteSeedRanking.roundSize).count < TasteSeedRanking.roundSize {
            pool.append(contentsOf: browsed.filter { isAvailable($0, shown: shown, picked: pickedIds) })
        }
        let next = TasteSeedRanking.round(pool, picks: picks, previous: rounds)
        if !next.ids.isEmpty { rounds.append(next) }
    }

    /// Back from a round. Leaving the first keeps every pick on the grid,
    /// for review and undo.
    func backFromRound() {
        guard !rounds.isEmpty, !isSaving else { return }
        if rounds.count == 1 {
            var order = browsed.map(\.contentId)
            for id in selected.map(\.contentId) where !order.contains(id) { order.append(id) }
            browseOrder = order
        }
        rounds.removeLast()
        moreFailed = false
    }

    // MARK: Saving

    /// Saves the viewer's changes. Returns true when everything was saved;
    /// `addedAny` reports whether a favorite was created on the way.
    private(set) var addedAny = false

    @discardableResult
    func save() async -> Bool {
        guard isReady, !isSaving, let api else { return false }
        isSaving = true
        saveError = nil
        defer { isSaving = false }

        do {
            // Settle uncertain earlier writes first: a retry must not resend
            // titles that were added.
            if !lockedIds.isEmpty { try await resolve(Array(lockedIds), api: api) }
        } catch {
            Self.logger.error("Favorites picker check failed: \(String(describing: error), privacy: .public)")
            saveError = AppLanguage.string(.tasteSeedSaveFailed)
            return false
        }

        let changed = editOrder.compactMap { id in edits[id].map { (id, $0) } }.filter { $0.1.picked != $0.1.saved }
        let add = changed.filter { $0.1.picked }.map(\.0)
        let remove = changed.filter { !$0.1.picked }.map(\.0)
        var pending: [String] = []
        do {
            // Additions first: the server waits for the profile's refresh
            // before answering, unless a removal already queued one.
            for start in stride(from: 0, to: add.count, by: APIv2Client.tasteSeedBatchLimit) {
                let batch = Array(add[start..<min(start + APIv2Client.tasteSeedBatchLimit, add.count)])
                pending = batch
                let added = try await api.submitTasteSeed(ids: batch)
                if added > 0 { await answered(api) }
                if added != batch.count {
                    // Some were favorites already, or some weren't written:
                    // read which before going on. Until a read settles a
                    // title it stays locked, so a retry can't resend it.
                    lockedIds.formUnion(batch)
                    try await resolve(batch, api: api)
                } else {
                    for id in batch { markSaved(id, true) }
                }
                pending = []
            }
            for id in remove {
                pending = [id]
                try await api.removeFavorite(id: id)
                markSaved(id, false)
                pending = []
            }
            refreshSurfaces()
            return true
        } catch {
            Self.logger.error("Favorites picker save failed: \(String(describing: error), privacy: .public)")
            if MutationDelivery(error) == .unconfirmed || error is PersonalStateMutationError {
                // The write may have landed. Hold those titles until a
                // membership read settles them.
                lockedIds.formUnion(pending)
                try? await resolve(pending, api: api)
            }
            refreshSurfaces()
            saveError = AppLanguage.string(.tasteSeedSaveFailed)
            return false
        }
    }

    /// Reads membership for `ids`, sets each baseline from it, and unlocks
    /// the titles it settled. Throws when any stays unknown.
    private func resolve(_ ids: [String], api: any FavoritesPickerAPI) async throws {
        var addedHere = false
        for id in ids {
            let member = try await api.isFavorite(id: id)
            if member, edits[id]?.picked == true, edits[id]?.saved == false { addedHere = true }
            markSaved(id, member)
            lockedIds.remove(id)
            await api.releaseHold(id: id)
        }
        if addedHere { await answered(api) }
    }

    private func markSaved(_ id: String, _ saved: Bool) {
        guard var edit = edits[id] else { return }
        edit.saved = saved
        edits[id] = edit
    }

    /// The task write went through; `answered` is final, so once is enough.
    private var taskRecorded = false

    private func answered(_ api: any FavoritesPickerAPI) async {
        addedAny = true
        guard !taskRecorded else { return }
        do {
            try await api.recordFavoritesAnswered()
            taskRecorded = true
        } catch {
            // Getting started keeps offering Pick favorites; the picks stay.
            Self.logger.error("Favorites task answer failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Home, For You, Favorites and the item pages read the new state.
    private func refreshSurfaces() {
        for (id, edit) in edits where edit.saved != (edit.item.userState?.isFavorite == true) {
            let key = CacheKey.itemUserState(id)
            let cached: UserItemState? = ResponseCache.shared.get(key)
            ResponseCache.shared.set(UserItemState(isFavorite: edit.saved,
                                                   inWatchlist: cached?.inWatchlist ?? edit.item.userState?.inWatchlist ?? false),
                                     for: key)
        }
        PersonalStateSync.invalidateDerivedLists()
    }
}
