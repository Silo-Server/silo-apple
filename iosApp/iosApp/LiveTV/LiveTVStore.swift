import Foundation

/// The server calls the Live TV screens make.
struct LiveTVService {
    var channels: () async throws -> LiveTVChannelList
    var firstPage: (() async throws -> LiveTVChannelList)?
    var supportsLive: @MainActor () -> Bool = { false }
    var collections: (_ includeHidden: Bool) async throws -> LiveTVCollectionList
    var guidePage: (LiveTVGuideQuery) async throws -> LiveTVGuidePage
    var onNowPage: (LiveTVOnNowQuery) async throws -> LiveTVOnNowPage = { _ in throw URLError(.unsupportedURL) }
    var program: (_ id: String) async throws -> LiveTVProgram
    var channel: (_ id: String) async throws -> LiveTVChannel
    var tune: (_ channelId: String) async throws -> LiveTVTune
    var setFavorite: (_ channelId: String, _ favorite: Bool) async throws -> Void
    var setCollectionHidden: (_ collectionId: String, _ hidden: Bool) async throws -> Void
    /// The profile's `tv.timezone` (whether the viewer set one) and this
    /// device's `tv.last_channel`.
    var readSettings: () async throws -> LiveTVSettings
    var writeLastChannel: (_ channelId: String) async throws -> Void
    /// Reads again whether the profile may use Live TV: its lineup changed,
    /// or the app was away.
    var refreshCapability: () -> Void = {}
    /// The events socket's `tv` channel, until the task is cancelled.
    var observeEvents: (_ onEvent: @escaping @MainActor (LiveTVEvent) -> Void) async -> Void = {
        await LiveTVRealtime.observe(onEvent: $0)
    }
    var homeRows: () async throws -> [LiveTVHomeRow] = { try await SiloAPI.shared.apiV2Client.liveTVHomeRows() }
    /// Whose Live TV rows Home may show now. Nil when it has none.
    var homeScope: @MainActor () -> LiveTVHomeScope? = { .current }

    static let live = LiveTVService(
        channels: { try await SiloAPI.shared.apiV2Client.liveTVChannels() },
        firstPage: { try await SiloAPI.shared.apiV2Client.liveTVChannelPage() },
        supportsLive: { LiveTVFeatureStore.shared.supportsLive },
        collections: { try await SiloAPI.shared.apiV2Client.liveTVCollections(includeHidden: $0) },
        guidePage: { try await SiloAPI.shared.apiV2Client.liveTVGuidePage($0) },
        onNowPage: { try await SiloAPI.shared.apiV2Client.liveTVOnNowPage($0) },
        program: { try await SiloAPI.shared.apiV2Client.liveTVProgram(id: $0) },
        channel: { try await SiloAPI.shared.apiV2Client.liveTVChannel(id: $0) },
        tune: { try await SiloAPI.shared.apiV2Client.tuneLiveTVChannel(id: $0) },
        setFavorite: { try await SiloAPI.shared.apiV2Client.setLiveTVFavorite(channelId: $0, favorite: $1) },
        setCollectionHidden: {
            try await SiloAPI.shared.apiV2Client.setLiveTVCollectionHidden(collectionId: $0, hidden: $1)
        },
        readSettings: {
            let values = try await SiloAPI.shared.getEffectiveValues(keys: [.tvTimezone, .tvLastChannel]).byKey
            var lastChannel: String?
            if case .string(let id)? = values[.tvLastChannel]?.value, !id.isEmpty { lastChannel = id }
            let zoneSource = values[.tvTimezone]?.source
            return LiveTVSettings(
                timeZoneIsSet: zoneSource != nil && zoneSource != .contractDefault,
                lastChannelId: lastChannel
            )
        },
        writeLastChannel: {
            // A phone's profile on loan may not write it.
            guard TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
            try await SiloAPI.shared.putValue(key: .tvLastChannel, scope: .profileDevice, value: .string($0))
        },
        refreshCapability: {
            Task { await LiveTVFeatureStore.shared.refresh() }
        }
    )
}

struct LiveTVSettings: Equatable, Sendable {
    /// The viewer chose a zone. Until then the guide shows the device's.
    var timeZoneIsSet = false
    var lastChannelId: String?
}

/// Runs one reload at a time. Requests that arrive close together are
/// answered by one run, a run in flight is never cut short, and a request
/// that arrives during it is answered by exactly one more run.
@MainActor
final class LiveTVReloader {
    private let settle: TimeInterval
    private let scheduler: LiveTVScheduler
    private let work: (_ done: @escaping @MainActor () -> Void) -> Void
    private var timer: LiveTVTimer?
    private var running = false
    private var again = false
    private var generation = 0

    init(
        settle: TimeInterval,
        scheduler: LiveTVScheduler,
        work: @escaping (_ done: @escaping @MainActor () -> Void) -> Void
    ) {
        self.settle = settle
        self.scheduler = scheduler
        self.work = work
    }

    /// Asks for a reload after the settle time.
    func request() {
        if running {
            again = true
            return
        }
        guard timer == nil else { return }
        timer = scheduler.schedule(after: settle) { [weak self] in
            self?.timer = nil
            self?.run()
        }
    }

    /// Asks for a reload now: the viewer changed what the guide shows.
    func requestNow() {
        if running {
            again = true
            return
        }
        timer?.cancel()
        timer = nil
        run()
    }

    /// Forgets pending requests. A run in flight finishes and is not followed.
    func cancel() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        running = false
        again = false
    }

    private func run() {
        running = true
        again = false
        let started = generation
        work { [weak self] in
            guard let self, started == self.generation else { return }
            self.running = false
            if self.again {
                self.again = false
                self.run()
            }
        }
    }
}

/// A Home card carries its scope into Channels. A row's See All action
/// carries the same scope without starting a player.
struct LiveTVHomeDestination: Equatable, Sendable {
    var favoritesOnly = false
    var collectionId: String?
    var group: String?
    var channel: LiveTVChannel?
}

/// The acting profile's Live TV: its channels, collections, guide window and
/// marks. Everything here belongs to one profile and is cleared by
/// ``reset()`` when the profile or server changes.
@MainActor
@Observable
final class LiveTVStore {
    static let shared = LiveTVStore()

    #if os(iOS) || os(tvOS)
    @ObservationIgnored private(set) var stream = LiveTVStreamPlayer()
    #endif

    /// The outgoing viewer's channel ends while its requests still have an
    /// owner, and none is tuned until `change` has replaced that owner.
    nonisolated static func retiringStream<Result: Sendable>(
        of tokenStore: TokenStore, before change: @Sendable () async throws -> Result
    ) async rethrows -> Result {
        #if os(iOS) || os(tvOS)
        if tokenStore === TokenStore.shared {
            return try await shared.stream.stopBeforeSwitch { try await change() }
        }
        #endif
        return try await change()
    }

    private(set) var homeRequestID = 0
    @ObservationIgnored private var homeDestination: LiveTVHomeDestination?

    func requestHomeDestination(_ destination: LiveTVHomeDestination) {
        homeDestination = destination
        homeRequestID &+= 1
    }

    /// Consume the latest selection only once the guide can present a player.
    /// Applying the scope in one step avoids an unfiltered read in between.
    func takeHomeDestination() -> LiveTVHomeDestination? {
        guard let destination = homeDestination else { return nil }
        homeDestination = nil
        returnChannelID = nil
        #if os(tvOS)
        tvPanel = nil
        tvGuideView = .onNow
        #endif
        shownView = .onNow
        let scope: Filter = destination.collectionId.map(Filter.collection)
            ?? (destination.favoritesOnly ? .favorites : .all)
        let requested = LiveTVListing(group: destination.group)
        if filter != scope || listing != requested {
            let changedScope = listing.completeScope != requested.completeScope
            listing = requested
            filter = scope
            reloadListing(scopeChanged: changedScope)
        }
        return destination
    }

    private(set) var fullGuideRequests = 0
    private(set) var returnChannelID: String?

    /// An explicit Full Guide action returns to the current broadcast, and is
    /// a choice of view like any other: Live opens on it next time.
    /// Ordinary Back keeps the guide's view and time window.
    func requestFullGuide(channelID: String?) {
        guideOpensAtTop = false
        returnChannelID = channelID
        fullGuideRequests &+= 1
        #if os(tvOS)
        stream.stop()
        tvGuideView = .fullGuide
        // On the channel, at now, wherever the viewer opened it from.
        tvPlace = nil
        #elseif os(iOS)
        stream.expanded = false
        #endif
        // A phone's profile on loan leaves nothing behind on this TV.
        if TokenStore.shared.temporaryOwnerSnapshot == nil { LiveTVGuideViewChoice.fullGuide.remember() }
        shownView = .fullGuide
        showNow()
        // Only a guide read in pages can lack the row.
        let missing = usesLiveGuide ? channelID.flatMap { guide?.row(for: $0) == nil ? $0 : nil } : nil
        #if os(tvOS)
        tvOpensAt = missing
        #endif
        let needsRow = missing != nil
        if guideLoad != .loading, guideStale || guideLoad == .failed || needsRow {
            guideLoad = .loading
            guideReloader.requestNow()
        }
    }

    @discardableResult
    func takeGuideReturnChannelID() -> String? {
        defer { returnChannelID = nil }
        return returnChannelID
    }

    #if os(tvOS)
    private(set) var tvGuideView = LiveTVGuideViewChoice.remembered()
    /// Counts the times the player closed, for the guide to take focus back.
    var tvPlayerClosings = 0
    var tvPanel: TVLiveTVPanel?
    /// Where the viewer was in the listings, also while they are elsewhere.
    @ObservationIgnored var tvPlace: TVLiveTVListingEntry?

    func selectTVView(_ choice: LiveTVGuideViewChoice) {
        tvPanel = nil
        tvGuideView = choice
        choice.remember()
    }

    /// Shows what there is, and again while the server still finds more.
    func previewTVSearch(_ text: String, everywhere: Bool = false, show: (LiveTVOnNowPage) -> Void) async throws {
        let since = scheduler.now
        while true {
            var page = try await previewTVSearch(text, everywhere: everywhere)
            try Task.checkCancellation()
            page.searchPartial = page.searchPartial == true && scheduler.now.timeIntervalSince(since) < Self.searchChecking
            show(page)
            guard page.searchPartial == true else { return }
            await withCheckedContinuation { next in
                _ = scheduler.schedule(after: Self.searchRetry) { next.resume() }
            }
            try Task.checkCancellation()
        }
    }

    /// Search drafts never change the guide, its filter, or its scroll position.
    /// `everywhere` leaves the guide's filter out.
    func previewTVSearch(_ text: String, everywhere: Bool = false) async throws -> LiveTVOnNowPage {
        var scope = listing
        scope.search = LiveTVListing.terms(text)
        scope.offset = 0
        if everywhere { (scope.group, scope.kind) = (nil, nil) }
        let searching = !scope.search.isEmpty
        var query = LiveTVOnNowQuery(limit: searching ? LiveTVOnNowLoader.pageLimit : 12,
                                     listing: scope, backdropWidth: backdropWidth)
        switch filter {
        case _ where everywhere: break
        case .all: break
        case .favorites: query.favoritesOnly = true
        case .collection(let id): query.collectionId = id
        }
        var found = try await service.onNowPage(query)
        // Channels found by name come before every program. Read past a long
        // run of them, or a word many channels share would hide the programs.
        for _ in 1..<Self.searchPages {
            guard searching, found.page?.hasMore == true, let cursor = found.page?.nextCursor,
                  found.items.last?.channel.matched?.by == "channel" else { break }
            query.cursor = cursor
            let next = try? await service.onNowPage(query)
            try Task.checkCancellation()
            // What was found so far still stands when the rest cannot be read.
            guard let next, next.lineupRevision == found.lineupRevision,
                  next.searchRevision == found.searchRevision else { break }
            found.items += next.items
            found.page = next.page
            if next.searchPartial == true { found.searchPartial = true }
        }
        return found
    }

    private static let searchPages = 5

    /// Opens the guide on a later program a search found. The guide is not
    /// narrowed to the search, so what surrounds the program is there too.
    func showTVProgram(on channelID: String, at date: Date, everywhere: Bool = false) -> TVLiveTVListingEntry {
        tvPanel = nil
        tvGuideView = .fullGuide
        shownView = .fullGuide
        if everywhere {
            setFilter(.all)
            setKind(nil)
        }
        search("")
        let entry = TVLiveTVListingEntry(channelID: channelID, time: date, wasAhead: true, onProgram: true)
        tvPlace = entry
        let now = serverNow
        let current = LiveTVGuideLoader.windowStart(now: now)
        // The hours from now on can already reach the program.
        followsNow = date < current.addingTimeInterval(LiveTVGuideLoader.window - LiveTVGuideLoader.step)
        holdsGuideWindow = true
        let start = LiveTVGuideLoader.clampStart(followsNow ? current : LiveTVGuideLoader.windowStart(now: date), now: now)
        let missing = guide?.row(for: channelID) == nil
        if start != windowStart || missing || guideStale || guideLoad == .failed {
            windowStart = start
            if missing { tvOpensAt = channelID }
            guideLoad = .loading
            guideReloader.requestNow()
        }
        return entry
    }

    /// A visit to another tab ends the jump to a channel from the player, and
    /// an On Now that a Home row opened. The viewer's own view stays.
    /// Events can be missed while the guide is off screen.
    func leaveTVGuide() {
        returnChannelID = nil
        tvGuideView = .remembered()
        tvPanel = nil
        guideStale = windowStart != nil
        onNowStale = onNow != nil
    }

    /// The channel a list that opens next is read around.
    @ObservationIgnored private var tvOpensAt: String?

    /// Focus is on an item of `view`, which shows `columns` of them in a row.
    /// Asks for the rows above the ones read so far a dozen rows before focus
    /// gets there.
    func loadEarlierRows(_ view: LiveTVGuideViewChoice, focusedAt index: Int?, columns: Int = 1, retry: Bool = true) {
        if let index, index < 12 * columns { loadMore(view, retry: retry, earlier: true) }
    }

    /// Focus is near the first row read so far, and the rows above it are not
    /// here yet. Up waits for them there instead of leaving the list.
    func holdsUp(_ view: LiveTVGuideViewChoice, focusedAt index: @autoclosure () -> Int?, columns: Int = 1) -> Bool {
        // There, rows that are not read yet can take focus.
        if view == .fullGuide, guide?.totalChannels != nil { return false }
        guard loadingMore.contains(view), let index = index(), index < 3 * columns else { return false }
        return (view == .onNow ? onNow?.startOffset : guide?.startOffset) ?? 0 > 0
    }

    /// The rows on screen, by their place in the whole list. Reads the ones
    /// around them. A held arrow can get so far past the rows held that those
    /// in between are no use any more.
    func guideShows(_ visible: Range<Int>) {
        guideVisible = visible
        guard usesLiveGuide, let guide, guide.totalChannels != nil, !visible.isEmpty, guideLoad != .loading,
              !guideOpensAtTop, !loadingMore.contains(.fullGuide), !moreFailed.contains(.fullGuide) else { return }
        let held = guide.startOffset..<guide.startOffset + guide.rows.count
        let isPast = visible.lowerBound > held.upperBound + LiveTVListing.pageSize
            || visible.upperBound < held.lowerBound - LiveTVListing.pageSize
        if isPast {
            pendingPage[.fullGuide] = .seek(max(0, visible.lowerBound - 12))
            seeksGuideRows = true
            loadingMore.insert(.fullGuide)
            guideReloader.requestNow()
        } else if visible.upperBound + 24 > held.upperBound, guide.hasMoreChannels {
            loadMore(.fullGuide)
        } else if visible.lowerBound < held.lowerBound + 12 {
            loadMore(.fullGuide, earlier: true)
        }
    }

    /// Rows without a page have no button to try again.
    private func retryGuideRows() {
        guard guide?.totalChannels != nil else { return }
        guideRetryTimer?.cancel()
        guideRetryTimer = scheduler.schedule(after: 2) { [weak self] in
            guard let self else { return }
            moreFailed.remove(.fullGuide)
            // A guide that is not on screen asks when it comes back.
            if shownView == .fullGuide, activations > 0 { guideShows(guideVisible) }
        }
    }

    /// Returning from the player should reuse the current lineup. Only
    /// refresh an old view or one whose schedule changed while it was hidden,
    /// and read a list again around the channel the viewer goes to when its
    /// pages do not hold it.
    func resumeTVListing(_ view: LiveTVGuideViewChoice, at channelID: String? = nil) {
        shownView = view
        guard (view == .onNow ? onNowLoad : guideLoad) != .loading else { return }
        // A channel the profile hid from its lists is in none of them.
        // What was on is as old as its start, so ask what was read since first.
        let known = channelID.flatMap { id in
            channel(id) ?? watchedChannel(id) ?? [stream.channel, stream.lastChannel].compactMap { $0 }.first { $0.id == id }
        }
        let wanted = known?.listed == false ? nil : channelID
        switch view {
        case .onNow:
            let missing = wanted.flatMap { onNow?.item(for: $0) == nil ? $0 : nil }
            let needsRow = missing.map { listsEveryChannel || guide?.row(for: $0) != nil } ?? false
            guard onNow == nil || onNowStale || onNowLoad == .failed || needsRow else { return }
            tvOpensAt = onNow == nil || needsRow ? missing : nil
            if tvOpensAt != nil { onNowOpensAtTop = false }
            // Don't seed Channels with rows the viewer is not at.
            if needsRow, usesLiveGuide, !loadingMore.contains(.onNow) { onNowLoad = .loading }
            showOnNow()
        case .fullGuide:
            let missing = wanted.flatMap { guide?.row(for: $0) == nil ? $0 : nil }
            let needsRow = usesLiveGuide && guide != nil
                && missing.map { listsEveryChannel || onNow?.item(for: $0) != nil } ?? false
            tvOpensAt = guide == nil || needsRow ? missing : nil
            if needsRow { guideStale = true }
            showGuide()
            if needsRow { guideLoad = .loading }
        }
    }

    /// Opens the player's channel list in the filter in use, or in another, and
    /// in `search`, on `channelID`. Reads around it when the rows held don't have it, so that a
    /// list without it afterwards doesn't hold it at all.
    func openPlayerList(at channelID: String?, filter next: Filter? = nil, search: String = "") {
        shownView = .onNow
        let terms = LiveTVListing.terms(search)
        let changes = listing.search != terms
            || (next.map { $0 != filter || listing.group != nil || listing.kind != nil } ?? false)
        listing.search = terms
        if let next {
            listing.group = nil
            listing.kind = nil
            filter = next
        }
        guard usesLiveGuide else {
            if changes { reloadListing(scopeChanged: true) }
            return
        }
        if changes {
            reloadListing(scopeChanged: true)
        } else if let channelID, onNow?.item(for: channelID) == nil {
            // Also drops the answer of a read that didn't look for it.
            listingRevision &+= 1
            clearPageRequests()
            onNow = nil
            onNowLoad = .loading
            opensOnNow = true
            onNowOpensAtTop = false
            onNowReloader.requestNow()
        } else {
            return resumeTVListing(.onNow, at: channelID)
        }
        tvOpensAt = channelID
    }

    #endif
    /// How long a search that is not finished is asked again, and how often.
    static let searchChecking: TimeInterval = 30
    static let searchRetry: TimeInterval = 1.5
    /// The search on screen may find more in a moment, so nothing found is not
    /// an answer yet.
    private(set) var isCheckingPrograms = false
    /// The kind explains an empty list, where no search does.
    var isEmptyOfKind: Bool { listing.kind != nil && listing.search.isEmpty }

    /// A list that a player over it hides, or that is on another tab.
    enum KindList { case guide, player }
    @ObservationIgnored private var kindListsOnScreen: Set<KindList> = []
    func noteKindList(_ list: KindList, onScreen: Bool) {
        if onScreen { kindListsOnScreen.insert(list) } else { kindListsOnScreen.remove(list) }
    }

    /// A channel joins a list of one kind when its next program starts, which
    /// no row on screen can tell. So the clock reads such a list again.
    private func refreshKind() {
        guard listing.kind != nil, loadingMore.isEmpty else { return }
        var guideShows = kindListsOnScreen.contains(.guide)
        #if !os(macOS)
        guideShows = guideShows && !stream.expanded
        #endif
        if guideShows || kindListsOnScreen.contains(.player) {
            refreshViews()
        } else {
            guideStale = true
            onNowStale = onNow != nil
        }
        if channelListOpen { channelListReloader.request() }
    }

    /// The server did not learn in time what is on, and says so with no
    /// channels. Rows that are held say more than that.
    private func isUnread(_ partial: Bool, rows: Int, in listing: LiveTVListing) -> Bool {
        partial && rows == 0 && listing.kind != nil
    }
    var emptySearchTitle: LocalizedStringResource { isCheckingPrograms ? .tvSearchCheckingPrograms : .searchEmpty }
    @ObservationIgnored private var searchPartialSince: Date?
    @ObservationIgnored private var searchTimer: LiveTVTimer?

    private func noteSearch(partial: Bool, in view: LiveTVGuideViewChoice) {
        searchTimer?.cancel()
        searchTimer = nil
        let now = scheduler.now
        searchPartialSince = partial ? searchPartialSince ?? now : nil
        isCheckingPrograms = searchPartialSince.map { now.timeIntervalSince($0) < Self.searchChecking } ?? false
        guard isCheckingPrograms else { return }
        searchTimer = scheduler.schedule(after: Self.searchRetry) { [weak self] in
            guard let self else { return }
            // The view that is not on screen is read again when it is shown.
            switch view {
            case .onNow: if shownView == .onNow { onNowReloader.requestNow() } else { onNowStale = true }
            case .fullGuide: if shownView == .fullGuide { guideReloader.requestNow() } else { guideStale = true }
            }
        }
    }

    /// What the guide's cells are tinted by, for each profile on this device.
    private var guideColors: [String: LiveTVGuideColor] = [:]
    var guideColor: LiveTVGuideColor {
        get {
            let profile = ServerRegistry.shared.activeProfileId ?? ""
            return guideColors[profile] ?? .remembered(for: profile)
        }
        set {
            let profile = ServerRegistry.shared.activeProfileId ?? ""
            guideColors[profile] = newValue
            newValue.remember(for: profile)
        }
    }

    // A search can change and return to the same value during one page read.
    @ObservationIgnored private var listingRevision = 0
    private(set) var listing = LiveTVListing()
    private(set) var loadingMore: Set<LiveTVGuideViewChoice> = []
    private(set) var moreFailed: Set<LiveTVGuideViewChoice> = []
    /// A window or revision change makes an offset unusable. Rebuild through
    /// the requested page, even when the same last row stays on screen.
    private enum PageRead: Equatable {
        case append, prepend, rebuild
        /// The rows from this place on, instead of the ones held.
        case seek(Int)
    }
    @ObservationIgnored private var pendingPage: [LiveTVGuideViewChoice: PageRead] = [:]
    var usesLiveGuide: Bool {
        #if os(iOS) || os(tvOS)
        service.supportsLive()
        #else
        false
        #endif
    }

    enum Filter: Hashable {
        case all
        case favorites
        case collection(String)

        var collectionID: String? {
            if case .collection(let id) = self { return id }
            return nil
        }
    }

    enum GuideLoad: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    /// A hide the viewer can still take back.
    struct HiddenCollection: Equatable, Identifiable {
        let collection: LiveTVCollection
        var id: String { collection.id }
    }

    enum ActionFailure: Equatable {
        case watch
        case favorite
        case collection
        case undoHide(name: String)
    }

    // MARK: State

    /// The initial channel page, or the scheduled player's list.
    private(set) var channels: [LiveTVChannel] = []
    /// The collections the profile is shown.
    private(set) var collections: [LiveTVCollection] = []
    /// Every collection the profile could show, hidden ones included.
    private(set) var manageableCollections: [LiveTVCollection]?
    private(set) var lineupRevision: String?
    private(set) var lineupLoaded = false
    private var lineupHasMore = false
    private(set) var filter: Filter = .all {
        didSet {
            // This also covers a collection being hidden or disappearing
            // during a refresh, outside the viewer's filter controls.
            if oldValue.collectionID != filter.collectionID { updateChannelListScope() }
        }
    }
    private(set) var guide: LiveTVGuideWindow?
    private(set) var guideLoad: GuideLoad = .idle
    private(set) var windowStart: Date?
    /// The channel a player is on, read by itself: what is on now and what
    /// follows, also for a channel the profile unlisted.
    private var watchedItem: LiveTVOnNowItem?
    private var watchedReadAt = Date.distantPast
    private var refusedChannelId: String?
    /// What every channel of the filter has on now and next: the landing
    /// view's cards, and the player's channel list.
    private(set) var onNow: LiveTVOnNow?
    /// Counts the times ``onNow`` was opened on the channel playing. Its lists
    /// go to that channel then, and move by themselves at no other time.
    private(set) var onNowOpenings = 0
    private(set) var onNowLoad: GuideLoad = .idle
    /// On Now of the whole lineup, whatever filter the guide is on: the
    /// player's channel list, kept current while that list is open.
    private(set) var lineupOnNow: LiveTVOnNow?
    /// The profile's zone as the last guide read named it.
    private(set) var zone: (name: String, utcOffsetSeconds: Int?)?
    /// The window is the one around now and moves with the clock. False once
    /// the viewer browsed to another time, until they come back to now.
    private(set) var followsNow = true
    /// The viewer looks at another time in a window that follows now. The
    /// clock then leaves the window where it is.
    @ObservationIgnored var holdsGuideWindow = false
    /// Counts the times the viewer asked for now, so a grid scrolled away
    /// in time comes back even when the window itself does not change.
    private(set) var nowRequests = 0
    /// The same for On Now, which starts over at its first card.
    private(set) var onNowResets = 0
    private(set) var onNowTopReads = 0
    @ObservationIgnored private var onNowOpensAtTop = false
    @ObservationIgnored private var onNowReadsDropped = 0
    /// Counts the times the viewer asked for the top of the guide.
    private(set) var guideResets = 0
    /// Counts the guides read for it. The rows on screen stay until one arrives.
    private(set) var guideTopReads = 0
    /// The next read of the guide starts at the first channel, whatever plays.
    @ObservationIgnored private var guideOpensAtTop = false
    @ObservationIgnored private var guideVisible = 0..<0
    /// The page on its way takes the place of the rows held.
    @ObservationIgnored private var seeksGuideRows = false
    @ObservationIgnored private var guideRetryTimer: LiveTVTimer?
    /// Goes up when a read of the guide already on its way is no longer wanted.
    @ObservationIgnored private var guideReadsDropped = 0
    private(set) var clock = LiveTVServerClock()
    private(set) var settings = LiveTVSettings()
    var hiddenCollection: HiddenCollection?
    var actionFailure: ActionFailure?

    // MARK: Internals

    @ObservationIgnored let service: LiveTVService
    #if os(tvOS)
    /// Where the player's channel list opens, when not at the channel playing.
    @ObservationIgnored var playerListEntry: String?
    #endif
    @ObservationIgnored private let scheduler: LiveTVScheduler
    @ObservationIgnored private var guideReloader: LiveTVReloader!
    @ObservationIgnored private var lineupReloader: LiveTVReloader!
    /// Bumped by `reset`; an answer from before it belongs to another profile.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var scheduleObservers: [UUID: (_ event: ScheduleChange) -> Void] = [:]
    @ObservationIgnored private var activations = 0
    @ObservationIgnored private var realtimeTask: Task<Void, Never>?
    @ObservationIgnored private var clockTimer: LiveTVTimer?
    /// A revision another answer named, whose lists are being read.
    @ObservationIgnored private var askedRevision: String?
    @ObservationIgnored private var lastLineupRead = 0
    @ObservationIgnored private var settingsReadsStarted = 0
    @ObservationIgnored private var lastAppliedSettingsRead = 0
    @ObservationIgnored private var channelWriteRevision = 0
    @ObservationIgnored private var manageRead = 0
    @ObservationIgnored private var lineupRetryTimer: LiveTVTimer?
    @ObservationIgnored private var watchedChannelId: String?
    @ObservationIgnored private var watchedSelection = 0
    @ObservationIgnored private var watchedTimer: LiveTVTimer?
    @ObservationIgnored private var watchedReloader: LiveTVReloader!
    @ObservationIgnored private var onNowReloader: LiveTVReloader!
    /// The channels whose cards are on screen now, and how many each has: a
    /// new card can appear before the one it replaces has gone.
    @ObservationIgnored private var onNowVisible: [String: Int] = [:]
    @ObservationIgnored private var onNowTimer: LiveTVTimer?
    /// The width, in pixels, pictures are asked for. Set by the screen.
    @ObservationIgnored var backdropWidth = 640
    /// The guide view on screen. Only that one is read when something
    /// changes; the other is marked stale and read when it is shown.
    @ObservationIgnored private var shownView: LiveTVGuideViewChoice?
    @ObservationIgnored private var guideStale = false
    @ObservationIgnored private var onNowStale = false
    @ObservationIgnored private var opensOnNow = false
    @ObservationIgnored private var opensGuide = false
    /// The list under the viewer's finger, or still moving after it.
    @ObservationIgnored private weak var movingList: AnyObject?
    @ObservationIgnored private var listRests: [CheckedContinuation<Void, Never>] = []
    /// The filter the held answers were read for.
    @ObservationIgnored private var onNowFilter: Filter?
    @ObservationIgnored private var guideFilter: Filter?
    /// This device's clock at the end of the last On Now read, whether it
    /// answered or failed. The floor between two reads counts from it.
    @ObservationIgnored private var onNowAttemptedAt: Date?
    @ObservationIgnored private var channelListOpen = false
    @ObservationIgnored private var channelListScope: LiveTVListing?
    @ObservationIgnored private var channelListCollectionID: String?
    @ObservationIgnored private var channelListTimer: LiveTVTimer?
    @ObservationIgnored private var channelListGeneration = 0
    @ObservationIgnored private var channelListReloader: LiveTVReloader!
    /// A favorite the viewer just set, kept over every answer that was
    /// asked for before its write finished.
    private struct PendingFavorite {
        let id = UUID()
        let favorite: Bool
        /// The read sequence when the write finished; nil while it runs.
        var writtenAt: Int?
    }
    @ObservationIgnored private var pendingFavorites: [String: PendingFavorite] = [:]
    @ObservationIgnored private var readSequence = 0
    @ObservationIgnored private var activeReads: Set<Int> = []
    @ObservationIgnored private var favoriteWrites: Task<Void, Never>?

    /// Events that arrive within this long are answered by one reload.
    static let reloadSettle: TimeInterval = 0.3
    /// How often an open screen checks that its window still holds now.
    static let clockTick: TimeInterval = 30
    /// How long a failed read of a new lineup waits before it is tried again.
    static let lineupRetry: TimeInterval = 15

    enum ScheduleChange: Equatable {
        /// The schedule may have changed; `lineupChanged` when the lists did.
        case mayHaveChanged(lineupChanged: Bool)
        /// The client was away (a socket reconnect): check what is on.
        case verify
    }

    #if os(iOS) || os(tvOS)
    convenience init(service: LiveTVService, scheduler: LiveTVScheduler, stream: LiveTVStreamPlayer) {
        self.init(service: service, scheduler: scheduler)
        self.stream = stream
    }
    #endif

    init(service: LiveTVService = .live, scheduler: LiveTVScheduler? = nil) {
        self.service = service
        let scheduler = scheduler ?? LiveTVSystemScheduler.shared
        self.scheduler = scheduler
        guideReloader = LiveTVReloader(settle: Self.reloadSettle, scheduler: scheduler) { [weak self] done in
            guard let self else { return done() }
            Task { @MainActor in
                await self.loadGuide()
                done()
            }
        }
        lineupReloader = LiveTVReloader(settle: Self.reloadSettle, scheduler: scheduler) { [weak self] done in
            guard let self else { return done() }
            Task { @MainActor in
                await self.loadLineup()
                done()
            }
        }
        watchedReloader = LiveTVReloader(settle: Self.reloadSettle, scheduler: scheduler) { [weak self] done in
            guard let self else { return done() }
            Task { @MainActor in
                await self.loadWatchedItem()
                done()
            }
        }
        onNowReloader = LiveTVReloader(settle: Self.reloadSettle, scheduler: scheduler) { [weak self] done in
            guard let self else { return done() }
            Task { @MainActor in
                await self.loadOnNow()
                done()
            }
        }
        channelListReloader = LiveTVReloader(settle: Self.reloadSettle, scheduler: scheduler) { [weak self] done in
            guard let self else { return done() }
            Task { @MainActor in
                await self.loadChannelListOnNow()
                done()
            }
        }
    }

    // MARK: Derived

    /// The server's time now, as far as its answers have shown it.
    var serverNow: Date { clock.serverNow(deviceNow: scheduler.now) }

    /// The zone guide times are shown in.
    var displayTimeZone: TimeZone {
        LiveTVTimeZone.display(
            guideZone: zone?.name, isSet: settings.timeZoneIsSet, utcOffsetSeconds: zone?.utcOffsetSeconds
        )
    }

    /// The channels the lists and the channel switcher show.
    var listedChannels: [LiveTVChannel] {
        let includeLive = usesLiveGuide
        return channels.filter { $0.listed && (!$0.isLive || includeLive) }
    }

    /// Mixed lineups use the guide's server-side query. Without live channels
    /// the lineup is held whole, so apply the same scope locally.
    func channelBrowserItems(search: String) -> [LiveTVOnNowItem]? {
        if usesLiveGuide {
            #if os(tvOS)
            if onNowLoad == .loading { return nil }
            #endif
            return onNow.map { currentBrowserRows($0.items, readAt: $0.serverTime) }
        }
        let query = LiveTVChannelSearch(search)
        var members: Set<String>?
        if let id = filter.collectionID, lineupOnNow == nil {
            // A linked collection can have thousands of members. Its IDs
            // are deliberately omitted and only the scoped read lists them.
            let ids = collections.first { $0.id == id }?.channelIds ?? []
            guard !ids.isEmpty else { return nil }
            members = Set(ids)
        }
        if listing.completeScope != nil && lineupOnNow == nil { return nil }
        let rows = lineupOnNow?.items ?? listedChannels.map { LiveTVOnNowItem(channel: $0) }
        let filtered = rows.filter { item in
            let channel = item.channel
            return channel.listed && (!channel.isLive || usesLiveGuide)
                && (filter != .favorites || channel.favorite) && (members?.contains(channel.id) ?? true)
                && query.matches(channel)
        }
        return currentBrowserRows(filtered, readAt: lineupOnNow?.serverTime)
    }

    /// The player can cross a boundary before the next lineup read is due.
    /// Advance cached slots without changing list membership or channel metadata.
    private func currentBrowserRows(_ rows: [LiveTVOnNowItem], readAt: Date?) -> [LiveTVOnNowItem] {
        let now = serverNow
        let watched = watchedItem
        var result = rows
        for (index, row) in rows.enumerated() {
            let boundary = row.now?.program.endAt ?? row.next?.program.startAt
            let expired = boundary.map { $0 <= now } ?? false
            if expired { result[index] = row.at(now) }
            guard let watched, watched.id == row.id else { continue }

            // A newer lineup can still describe the next slot or a gap
            // after its original program ends. Fall back only when exhausted.
            let exhausted = expired && result[index].now == nil && result[index].next == nil
            if exhausted || (readAt ?? .distantPast) <= watchedReadAt {
                var current = watched.at(now)
                current.channel = row.channel
                result[index] = current
            }
        }
        return result
    }

    func channel(_ id: String) -> LiveTVChannel? {
        onNow?.item(for: id)?.channel ?? guide?.row(for: id)?.channel ?? channels.first { $0.id == id }
    }

    /// The channel being watched as last read, which an administrator can have
    /// changed since it was opened.
    func watchedChannel(_ id: String) -> LiveTVChannel? {
        watchedItem?.id == id ? watchedItem?.channel : nil
    }

    /// Nothing narrows the lists, so they follow the lineup.
    private var listsEveryChannel: Bool { filter == .all && listing.search.isEmpty && listing.completeScope == nil }

    /// Whether every channel is known, so a missing neighbour is final.
    var lineupIsComplete: Bool { lineupLoaded && !lineupHasMore }

    /// The channel after (`step` 1) or before (`step` -1) `channelId` in
    /// lineup order, wrapping around. Nil when there is no other channel, or
    /// when the rows read so far do not reach it.
    func neighbour(of channelId: String, step: Int) -> LiveTVChannel? {
        guard lineupIsComplete else { return loadedNeighbour(of: channelId, step: step) }
        let list = listedChannels
        guard !list.isEmpty else { return nil }
        guard let index = list.firstIndex(where: { $0.id == channelId }) else {
            return list.first { $0.id != channelId }
        }
        guard list.count > 1 else { return nil }
        return list[(index + step + list.count) % list.count]
    }

    /// A lineup can hold thousands of channels. While nothing filters the
    /// rows on screen they are a part of it, and answer most steps at once.
    private func loadedNeighbour(of channelId: String, step: Int) -> LiveTVChannel? {
        guard listsEveryChannel else { return nil }
        for rows in [onNow?.items.map(\.channel), guide?.rows.map(\.channel)].compactMap({ $0 }) {
            if let index = rows.firstIndex(where: { $0.id == channelId }), rows.indices.contains(index + step),
               !rows[index + step].isLive || usesLiveGuide {
                return rows[index + step]
            }
        }
        return nil
    }

    #if os(iOS)
    /// The remote for a TV that is on a channel has channel up and down.
    @ObservationIgnored var remoteStepsThroughLineup = false {
        didSet {
            if remoteStepsThroughLineup, !oldValue, !lineupIsComplete { lineupReloader.requestNow() }
        }
    }

    /// As ``neighbour(of:step:)``, whatever the lists on this phone are
    /// narrowed to. Nil also for a channel this profile does not have.
    func lineupNeighbour(of channelId: String, step: Int) -> LiveTVChannel? {
        let includeLive = usesLiveGuide
        let list = channels.filter { $0.listed && (!$0.isLive || includeLive) }
        guard lineupIsComplete, list.count > 1, let index = list.firstIndex(where: { $0.id == channelId }) else { return nil }
        return list[(index + step + list.count) % list.count]
    }
    #endif

    #if os(tvOS)
    /// How long a channel that is starting has the network to itself.
    static let completeLineupDelay: TimeInterval = 5
    /// The player's steps can need every channel, and refreshes then keep it so.
    @ObservationIgnored private var wantsCompleteLineup = false
    @ObservationIgnored private var completeLineupTimer: LiveTVTimer?
    /// A step that waits longer than this for the lineup would come as a surprise.
    static let stepPatience: TimeInterval = 10
    /// Steps the rows read so far could not answer, the channel they start
    /// from and when the last one was pressed.
    @ObservationIgnored private var pendingSteps = (from: "", count: 0, at: Date.distantPast)

    func canStep(from channelId: String) -> Bool {
        !lineupIsComplete || neighbour(of: channelId, step: 1) != nil
    }

    /// Down on the remote is the next channel (positive), Up the one before.
    /// A step past the rows read so far waits for the whole lineup, so no
    /// press is lost.
    func stepChannel(_ steps: Int) {
        guard let current = stream.channel?.id, let origin = stream.stepOrigin?.id else { return }
        let waits = pendingSteps.from == origin && scheduler.now.timeIntervalSince(pendingSteps.at) < Self.stepPatience
        var left = steps + (waits ? pendingSteps.count : 0)
        var target: LiveTVChannel?
        while left != 0, let next = neighbour(of: target?.id ?? origin, step: left.signum()) {
            target = next
            // On the way back from a refused channel, the one playing is no change.
            if origin == current || next.id != current { left -= left.signum() }
        }
        if let target { stream.tune(target, store: self) }
        pendingSteps = (stream.stepOrigin?.id ?? origin, lineupIsComplete ? 0 : left, scheduler.now)
        if pendingSteps.count != 0 { readCompleteLineup() }
    }

    /// Leaving the player takes back a step that still waits for the lineup.
    func dropWaitingSteps() {
        pendingSteps.count = 0
    }

    private func readCompleteLineup() {
        completeLineupTimer?.cancel()
        completeLineupTimer = nil
        // A read on its way, or its retry, already brings every channel.
        guard !wantsCompleteLineup else { return }
        wantsCompleteLineup = true
        if !lineupIsComplete { lineupReloader.requestNow() }
    }

    /// Reading thousands of channels must not compete with the picture. Do it
    /// at once only when neither neighbour is known yet.
    private func prepareSteps(from channelId: String?) {
        guard let channelId else {
            completeLineupTimer?.cancel()
            completeLineupTimer = nil
            wantsCompleteLineup = false
            dropWaitingSteps()
            return
        }
        guard usesLiveGuide, !wantsCompleteLineup else { return }
        if lineupIsComplete {
            wantsCompleteLineup = true
        } else if neighbour(of: channelId, step: 1) == nil, neighbour(of: channelId, step: -1) == nil {
            readCompleteLineup()
        } else {
            completeLineupTimer?.cancel()
            completeLineupTimer = scheduler.schedule(after: Self.completeLineupDelay) { [weak self] in
                self?.readCompleteLineup()
            }
        }
    }
    #endif

    // MARK: Lifecycle

    /// A Live TV screen or a channel playing came up: keep the events socket open.
    func activate() {
        activations += 1
        startWatching()
        #if os(tvOS)
        if shownView == .fullGuide { guideShows(guideVisible) }
        #endif
    }

    func deactivate() {
        activations = max(0, activations - 1)
        guard activations == 0 else { return }
        stopWatching()
    }

    /// Opens the events socket and starts the clock check, unless they run.
    private func startWatching() {
        if realtimeTask == nil {
            realtimeTask = Task { [weak self] in
                await self?.service.observeEvents { event in
                    self?.handle(event)
                }
            }
        }
        if clockTimer == nil { armClockTimer() }
        if onNowTimer == nil { armOnNowTimer() }
    }

    private func stopWatching() {
        realtimeTask?.cancel()
        realtimeTask = nil
        clockTimer?.cancel()
        clockTimer = nil
        onNowTimer?.cancel()
        onNowTimer = nil
    }

    private func armClockTimer() {
        clockTimer = scheduler.schedule(after: Self.clockTick) { [weak self] in
            guard let self else { return }
            self.clockTimer = nil
            guard self.activations > 0 else { return }
            self.followClock()
            self.refreshKind()
            self.armClockTimer()
        }
    }

    /// Forgets everything: the profile or the server changed.
    func reset() {
        homeDestination = nil
        returnChannelID = nil
        #if os(iOS) || os(tvOS)
        stream.reset()
        #endif
        #if os(tvOS)
        tvGuideView = .remembered()
        tvPanel = nil
        tvPlace = nil
        tvOpensAt = nil
        prepareSteps(from: nil)
        #endif
        listing = LiveTVListing()
        clearPageRequests()
        generation &+= 1
        guideReloader.cancel()
        lineupReloader.cancel()
        lineupRetryTimer?.cancel()
        lineupRetryTimer = nil
        askedRevision = nil
        watchedReloader.cancel()
        watchedChannelId = nil
        watchedItem = nil
        refusedChannelId = nil
        watchedTimer?.cancel()
        watchedTimer = nil
        onNowReloader.cancel()
        onNowTimer?.cancel()
        onNowTimer = nil
        onNowVisible = [:]
        onNow = nil
        onNowLoad = .idle
        onNowFilter = nil
        guideFilter = nil
        onNowAttemptedAt = nil
        guideStale = false
        onNowStale = false
        opensOnNow = false
        opensGuide = false
        guideOpensAtTop = false
        onNowOpensAtTop = false
        rowsMove(false, in: movingList ?? self)
        closeChannelList()
        pendingFavorites = [:]
        activeReads.removeAll()
        zone = nil
        // The screens that are up stay up through a profile switch and still
        // count: the socket is opened again for the new profile, and each
        // screen's own `deactivate` still takes one off.
        stopWatching()
        if activations > 0 { startWatching() }
        channels = []
        collections = []
        closeManageableCollections()
        lineupRevision = nil
        lineupLoaded = false
        lineupHasMore = false
        filter = .all
        guide = nil
        guideLoad = .idle
        windowStart = nil
        followsNow = true
        holdsGuideWindow = false
        clock = LiveTVServerClock()
        #if os(macOS)
        clearSavedChannel()
        #endif
        settings = LiveTVSettings()
        hiddenCollection = nil
        actionFailure = nil
    }

    // MARK: Schedule observers

    /// Registers a channel session to hear when it should look at its channel
    /// again. Returns the token that removes it.
    func addScheduleObserver(_ observer: @escaping (_ event: ScheduleChange) -> Void) -> UUID {
        let token = UUID()
        scheduleObservers[token] = observer
        return token
    }

    func removeScheduleObserver(_ token: UUID) {
        scheduleObservers[token] = nil
    }

    private func notify(_ change: ScheduleChange) {
        for observer in scheduleObservers.values { observer(change) }
    }

    // MARK: Reads

    /// The Full Guide came up: at the window the viewer left, or at now.
    /// A guide that went stale behind On Now is read again.
    func showGuide() {
        shownView = .fullGuide
        guard windowStart != nil else { return showNow() }
        followClock()
        if guideStale || guideLoad == .failed {
            opensGuide = true
            guideReloader.requestNow()
        }
    }

    /// Reads the view on screen again and marks the other stale: a schedule
    /// or lineup change, a return to the app, this profile's own write.
    /// The other view is read when the viewer switches to it.
    ///
    /// `justRead` names the view whose own answer brought the news: it is
    /// current already and is not read a second time.
    private func refreshViews(now: Bool = false, justRead: LiveTVGuideViewChoice? = nil) {
        let request: (LiveTVReloader) -> Void = { now ? $0.requestNow() : $0.request() }
        if justRead != .fullGuide, windowStart != nil {
            if shownView == .fullGuide { request(guideReloader) } else { guideStale = true }
        }
        if justRead != .onNow {
            if shownView == .onNow { request(onNowReloader) } else if onNow != nil { onNowStale = true }
        }
        if channelListOpen { request(channelListReloader) }
    }

    /// The lists and the settings without the guide: what a player needs.
    func openLineup() async {
        async let lineup: Void = loadLineup()
        async let settings: Void = loadSettings()
        _ = await (lineup, settings)
        #if os(macOS)
        // A hidden scheduled channel can still open by ID. Verify it before
        // offering Watch, since the saved ID could also name a live stream.
        if let id = self.settings.lastChannelId, channel(id) == nil {
            _ = await verifySavedChannel(id).value
        }
        #endif
    }

    // MARK: On now

    /// A screen that shows On Now came up, or wants it fresh.
    func showOnNow() {
        shownView = .onNow
        opensOnNow = !onNowOpensAtTop
        if onNow == nil { onNowLoad = .loading }
        onNowReloader.requestNow()
    }

    /// Without live channels the player's list filters a complete lineup
    /// locally. Read it separately from the guide and keep it current only
    /// while visible.
    func openChannelList() {
        channelListOpen = true
        channelListScope = listing.completeScope
        channelListCollectionID = filter.collectionID
        channelListReloader.requestNow()
    }

    private func updateChannelListScope() {
        guard channelListOpen, channelListScope != listing.completeScope || channelListCollectionID != filter.collectionID else { return }
        closeChannelList()
        openChannelList()
    }

    func closeChannelList() {
        channelListOpen = false
        channelListScope = nil
        channelListCollectionID = nil
        channelListGeneration &+= 1
        channelListTimer?.cancel()
        channelListTimer = nil
        channelListReloader.cancel()
        lineupOnNow = nil
    }

    private func loadChannelListOnNow() async {
        guard channelListOpen else { return }
        let asked = channelListGeneration
        channelListTimer?.cancel()
        channelListTimer = nil
        let sequence = beginRead()
        defer { endRead(sequence) }
        let scheduler = self.scheduler
        let service = self.service
        do {
            let answer = try await LiveTVOnNowLoader.load(
                LiveTVOnNowRequest(collectionId: channelListCollectionID, scope: channelListScope, backdropWidth: backdropWidth),
                now: { scheduler.now }, readPage: service.onNowPage
            )
            guard asked == channelListGeneration, channelListOpen else { return }
            clock.note(serverTime: answer.serverTime, receivedAt: answer.receivedAt)
            if isUnread(answer.searchPartial, rows: answer.items.count, in: listing) {
                armChannelListTimer(at: serverNow.addingTimeInterval(LiveTVOnNowRefresh.floor))
                return
            }
            lineupOnNow = answer
            overlayFavorites(readStarted: sequence)
            note(lineupRevision: answer.lineupRevision)
            let due = LiveTVOnNowRefresh.nextRead(
                items: answer.items, visible: Set(answer.items.map(\.id)), lastRead: serverNow
            )
            armChannelListTimer(at: due ?? serverNow.addingTimeInterval(LiveTVOnNowRefresh.idle))
        } catch {
            guard asked == channelListGeneration else { return }
            if LiveTVRefusal(error) == .notFound, channelListCollectionID != nil {
                setFilter(.all)
                lineupReloader.requestNow()
                return
            }
            handleRefusal(error)
            armChannelListTimer(at: serverNow.addingTimeInterval(LiveTVOnNowRefresh.floor))
        }
    }

    // The player lists channels outside the guide filter. Their program
    // boundaries must wake the list even when no guide cards are visible.
    private func armChannelListTimer(at due: Date) {
        guard channelListOpen else { return }
        let wait = min(Self.clockTick, max(0, due.timeIntervalSince(serverNow)))
        channelListTimer = scheduler.schedule(after: wait) { [weak self] in
            guard let self, self.channelListOpen else { return }
            self.channelListTimer = nil
            if self.serverNow >= due {
                self.channelListReloader.request()
            } else {
                self.armChannelListTimer(at: due)
            }
        }
    }

    /// A card came on screen or left it. Only cards on screen decide when
    /// the clock reads On Now again.
    func noteOnNowCard(_ channelId: String, visible: Bool) {
        let before = onNowVisible[channelId] ?? 0
        let after = max(0, before + (visible ? 1 : -1))
        onNowVisible[channelId] = after == 0 ? nil : after
        if (before == 0) != (after == 0) { armOnNowTimer() }
    }

    /// Whether a list has the card loaded. The player's own list counts too.
    func hasOnNowCard(_ channelId: String) -> Bool { onNowVisible[channelId] != nil }

    /// A list of On Now rows began to move, or came to rest.
    func rowsMove(_ moving: Bool, in list: AnyObject) {
        if moving { movingList = list } else if movingList === list { movingList = nil }
        guard movingList == nil else { return }
        let waiting = listRests
        listRests = []
        waiting.forEach { $0.resume() }
    }

    /// Rows that come or go above the ones on screen can be made up for only
    /// while the list rests. During a scroll or its bounce they would jump.
    private func rowsRest() async {
        while movingList != nil { await withCheckedContinuation { listRests.append($0) } }
    }

    private func armOnNowTimer() {
        onNowTimer?.cancel()
        onNowTimer = nil
        guard activations > 0, let due = nextOnNowRead() else { return }
        // A wait is counted on this device's clock; cap it so a device that
        // slept looks again soon after it wakes.
        let wait = min(Self.clockTick, max(0, due.timeIntervalSince(serverNow)))
        onNowTimer = scheduler.schedule(after: wait) { [weak self] in
            guard let self else { return }
            self.onNowTimer = nil
            if self.serverNow >= due {
                self.onNowReloader.request()
            } else {
                self.armOnNowTimer()
            }
        }
    }

    /// The server time of the next read the clock asks for. The floor counts
    /// from the last attempt, answered or not, so a failing server is asked
    /// no more often than a working one however the cards scroll.
    private func nextOnNowRead() -> Date? {
        let lastAttempt = (onNowAttemptedAt ?? onNow?.receivedAt).map { clock.serverNow(deviceNow: $0) }
        guard let onNow else {
            // A first read that failed is tried again while its view is up.
            guard onNowLoad == .failed, shownView == .onNow, let lastAttempt else { return nil }
            return lastAttempt.addingTimeInterval(LiveTVOnNowRefresh.floor)
        }
        if onNowLoad == .failed, shownView == .onNow, let lastAttempt {
            return lastAttempt.addingTimeInterval(LiveTVOnNowRefresh.floor)
        }
        return LiveTVOnNowRefresh.nextRead(
            items: onNow.items, visible: Set(onNowVisible.keys), lastRead: lastAttempt ?? serverNow
        )
    }

    func beginRead() -> Int {
        readSequence += 1
        activeReads.insert(readSequence)
        return readSequence
    }

    func endRead(_ sequence: Int) {
        guard activeReads.remove(sequence) != nil, !pendingFavorites.isEmpty else { return }
        // A lineup refresh may finish before an older guide or card read.
        // Keep each star until every read that could predate it has returned.
        let oldest = activeReads.min() ?? (readSequence + 1)
        for (id, mark) in pendingFavorites {
            if let writtenAt = mark.writtenAt, writtenAt < oldest { pendingFavorites[id] = nil }
        }
    }

    private func loadOnNow() async {
        let asked = generation
        let askedFilter = filter
        let revision = listingRevision
        let askedListing = listing
        let sequence = beginRead()
        defer { endRead(sequence) }
        let dropped = onNowReadsDropped
        let opensAtTop = onNowOpensAtTop
        let page = pendingPage.removeValue(forKey: .onNow)
        let more = !opensAtTop && (page == .append || page == .prepend)
        // Only a list that is being opened goes to a channel. A refresh reads
        // the rows it has: the viewer may have scrolled on.
        #if os(tvOS)
        let wanted = tvOpensAt
        #else
        let wanted = watchedChannelId
        #endif
        let around = !opensAtTop && !more && (opensOnNow || onNow == nil) && onNow?.item(for: wanted ?? "") == nil ? wanted : nil
        if !more { opensOnNow = false }
        defer {
            if page != nil, asked == generation, revision == listingRevision, pendingPage[.onNow] == nil {
                loadingMore.remove(.onNow)
            }
        }
        var request = LiveTVOnNowRequest(scope: askedListing.completeScope, backdropWidth: backdropWidth)
        if usesLiveGuide {
            var count = onNow?.items.count ?? 0
            if page == .rebuild { count += LiveTVListing.pageSize }
            let start = onNow?.startOffset ?? 0
            request.listing = opensAtTop ? askedListing.range(after: start == 0 ? count : 0, appending: false)
                : page == .prepend ? askedListing.range(before: start)
                : askedListing.range(after: count, appending: more, from: start)
        }
        switch askedFilter {
        case .all: break
        case .favorites: request.favoritesOnly = true
        case .collection(let id): request.collectionId = id
        }
        do {
            let scheduler = self.scheduler
            let service = self.service
            let answer = try await opening(around: around, in: askedListing, plain: request.listing) { listing in
                request.listing = listing
                return try await LiveTVOnNowLoader.load(request, now: { scheduler.now }, readPage: service.onNowPage)
            }
            if page != .append { await rowsRest() }
            guard asked == generation else { return }
            // The viewer changed the filter while this read ran; the read
            // after it shows.
            guard revision == listingRevision, askedFilter == filter, askedListing == listing,
                  dropped == onNowReadsDropped else { return }
            clock.note(serverTime: answer.serverTime, receivedAt: answer.receivedAt)
            zone = (answer.timezone, answer.utcOffsetSeconds)
            onNowAttemptedAt = scheduler.now
            if !more, isUnread(answer.searchPartial, rows: answer.items.count, in: askedListing), onNow?.items.isEmpty == false {
                onNowStale = false
                onNowLoad = .loaded
                noteSearch(partial: true, in: .onNow)
                armOnNowTimer()
                return
            }
            if !more, answer.items.isEmpty, answer.startOffset > 0 {
                // The list became shorter than where these rows began.
                onNow = nil
                onNowLoad = .loading
                onNowReloader.requestNow()
                return
            }
            if more, var held = onNow {
                guard held.lineupRevision == answer.lineupRevision, held.searchRevision == answer.searchRevision else {
                    pendingPage[.onNow] = .rebuild
                    onNowReloader.requestNow()
                    return
                }
                let seen = Set(held.items.map(\.id))
                let additions = answer.items.filter { !seen.contains($0.id) }
                if page == .prepend {
                    held.items.insert(contentsOf: additions, at: 0)
                    held.startOffset = answer.startOffset
                } else {
                    held.items.append(contentsOf: additions)
                    held.hasMoreChannels = !additions.isEmpty && answer.hasMoreChannels
                }
                onNow = held
            } else {
                if opensAtTop {
                    onNowOpensAtTop = false
                    onNowTopReads &+= 1
                }
                onNow = answer
                if let around, answer.item(for: around) != nil { onNowOpenings &+= 1 }
                #if os(tvOS)
                if tvOpensAt == wanted { tvOpensAt = nil }
                #endif
            }
            moreFailed.remove(.onNow)
            onNowFilter = askedFilter
            onNowStale = false
            onNowLoad = .loaded
            noteSearch(partial: answer.searchPartial, in: .onNow)
            overlayFavorites(readStarted: sequence)
            note(lineupRevision: answer.lineupRevision, readBy: .onNow)
            armOnNowTimer()
        } catch {
            guard asked == generation, revision == listingRevision, askedFilter == filter, askedListing == listing,
                  dropped == onNowReadsDropped else { return }
            onNowAttemptedAt = scheduler.now
            if around != nil { opensOnNow = true }
            if opensAtTop { onNowOpensAtTop = false }
            if page != nil {
                moreFailed.insert(.onNow)
                handleRefusal(error)
                return
            }
            if LiveTVRefusal(error) == .notFound, case .collection = askedFilter {
                // The collection left the profile's lineup under the read.
                filter = .all
                lineupReloader.requestNow()
                onNowReloader.requestNow()
                return
            }
            // Cards read for another filter are not this filter's: they go,
            // and the view says the read failed.
            if onNowFilter != askedFilter { onNow = nil }
            onNowLoad = .failed
            handleRefusal(error)
            // What is on screen is tried again after the floor: cards that
            // would go on naming programs that are over, or the failure view.
            armOnNowTimer()
        }
    }

    /// A player is on `channelId` (nil: on none). Its item is read now, when
    /// a new program starts and when the guide changes.
    func watchChannel(_ channelId: String?) {
        guard channelId != watchedChannelId else { return }
        watchedSelection &+= 1
        watchedTimer?.cancel()
        watchedTimer = nil
        watchedItem = nil
        refusedChannelId = nil
        watchedChannelId = channelId
        #if os(tvOS)
        if let channelId { returnChannelID = channelId }
        prepareSteps(from: channelId)
        #endif
        if channelId != nil { watchedReloader.requestNow() }
    }

    func refreshWatchedChannel() {
        if watchedChannelId != nil { watchedReloader.request() }
    }

    /// The channel item advances on its own clock, including live streams
    /// that never run the scheduled tuner. It is read again only if missing.
    func watchedProgramChanged() {
        if let watchedItem {
            // A tune can beat the station timer when joining near a boundary.
            self.watchedItem = watchedItem.at(serverNow)
        } else {
            refreshWatchedChannel()
        }
    }

    /// A station read is independent of the guide's scroll position, query
    /// and collection. A missing next slot in that answer is authoritative.
    /// With `lineup`, only an answer read from that lineup counts: an earlier
    /// one can hold channels the profile has lost since.
    func currentItem(for channelId: String, at now: Date, lineup: String? = nil) -> LiveTVOnNowItem? {
        guard refusedChannelId != channelId else { return nil }
        if lineup == nil, let watchedItem, watchedItem.id == channelId { return watchedItem.at(now) }
        let answers = [lineupOnNow, onNowStale ? nil : onNow].compactMap { $0 }.filter { lineup == nil || $0.lineupRevision == lineup }
        for answer in answers.sorted(by: { $0.serverTime > $1.serverTime }) {
            guard let item = answer.item(for: channelId) else { continue }
            if let program = item.now?.program {
                guard program.startAt <= now, now < program.endAt else { continue }
            } else if item.next.map({ $0.program.startAt <= now }) == true {
                continue
            }
            return item
        }
        return nil
    }

    func nowAndNext(for channelId: String) -> (now: LiveTVGuideBlock?, next: LiveTVGuideBlock?) {
        guard refusedChannelId != channelId else { return (nil, nil) }
        let now = serverNow
        if let item = currentItem(for: channelId, at: now) {
            let block: (LiveTVOnNowSlot) -> LiveTVGuideBlock = {
                LiveTVGuideBlock(channelId: channelId, start: $0.program.startAt,
                                 end: $0.program.endAt, program: $0.program)
            }
            if item.now == nil, let gap = guide?.row(for: channelId)?.nowAndNext(at: now).now, !gap.hasListing {
                // A guide gap is still a focusable interval with Details.
                return (gap, item.next.map(block))
            }
            return (item.now.map(block), item.next.map(block))
        }
        guard let found = guide?.row(for: channelId)?.nowAndNext(at: now), found.now != nil else { return (nil, nil) }
        return found
    }

    /// A guide parked on Later can have the same station but cannot tell
    /// what follows the selected program. Verify the broadcast as well.
    func nextBlock(after selected: LiveTVGuideBlock, at now: Date) -> LiveTVGuideBlock? {
        guard selected.start <= now, now < selected.end, refusedChannelId != selected.channelId else { return nil }
        let id = selected.channelId
        if let item = currentItem(for: id, at: now) {
            guard selected.shortProgramCount > 0 || item.now?.program.id == selected.program?.id,
                  let program = item.next?.program, program.startAt > now else { return nil }
            return LiveTVGuideBlock(channelId: id, start: program.startAt, end: program.endAt, program: program)
        }
        guard let row = guide?.row(for: id) else { return nil }
        let drawn = row.gridBlocks(shorterThan: LiveTVGuideBlock.shortProgram)
        guard let index = drawn.firstIndex(where: { $0.start <= now && now < $0.end }),
              drawn[index] == selected || drawn[index].isSameBroadcast(as: selected) else { return nil }
        return drawn[(index + 1)...].first { $0.hasListing }
    }

    private func scheduleWatchedUpdate(after delay: TimeInterval, retry: Bool = false) {
        watchedTimer?.cancel()
        watchedTimer = scheduler.schedule(after: delay) { [weak self] in
            guard let self, watchedChannelId != nil else { return }
            watchedTimer = nil
            if !retry, let item = watchedItem?.at(serverNow), item.next != nil {
                updateWatchedItem(item)
            } else {
                watchedReloader.requestNow()
            }
        }
    }

    private func updateWatchedItem(_ item: LiveTVOnNowItem) {
        watchedItem = item
        let boundary = item.now?.program.endAt ?? item.next?.program.startAt
        let wait = boundary?.timeIntervalSince(serverNow) ?? LiveTVOnNowRefresh.idle
        scheduleWatchedUpdate(after: max(3, wait))
    }

    /// A guide may group many short clips into one nameless block. The
    /// station's On Now item is the only read that names each clip.
    private func loadWatchedItem() async {
        guard let id = watchedChannelId else { return }
        let asked = generation
        let selection = watchedSelection
        do {
            let page = try await service.onNowPage(LiveTVOnNowQuery(limit: 1, channelId: id, upcoming: 5))
            guard asked == generation, selection == watchedSelection else { return }
            guard let item = page.items.first, item.id == id else { throw URLError(.badServerResponse) }
            clock.note(serverTime: page.serverTime, receivedAt: scheduler.now)
            zone = (page.timezone, page.utcOffsets?.first?.utcOffsetSeconds)
            refusedChannelId = nil
            watchedReadAt = page.serverTime
            updateWatchedItem(item)
            note(lineupRevision: page.lineupRevision)
        } catch {
            guard asked == generation, selection == watchedSelection else { return }
            if [.notFound, .disabled].contains(LiveTVRefusal(error)) {
                watchedItem = nil
                watchedTimer?.cancel()
                watchedTimer = nil
                refusedChannelId = id
                handleRefusal(error)
            } else {
                scheduleWatchedUpdate(after: LiveTVOnNowRefresh.floor, retry: true)
            }
        }
    }

    /// One guide read, with what every guide read teaches: the server's
    /// time and the profile's zone.
    private func readGuide(_ request: LiveTVGuideRequest) async throws -> LiveTVGuideWindow {
        let asked = generation
        let scheduler = self.scheduler
        let service = self.service
        var window = try await LiveTVGuideLoader.load(request, now: { scheduler.now }, readPage: service.guidePage)
        window.rows.removeAll { !$0.channel.supportsPlayback }
        guard asked == generation else { return window }
        if let serverTime = window.serverTime, let receivedAt = window.receivedAt {
            clock.note(serverTime: serverTime, receivedAt: receivedAt)
        }
        zone = (window.timezone, window.utcOffsetSeconds)
        return window
    }

    /// The app is in front again: the guide may be hours old, and the
    /// profile's access may have changed meanwhile.
    func cameToFront() {
        service.refreshCapability()
        followClock()
        refreshWatchedChannel()
        refreshViews()
    }

    private func retryLineup() {
        guard lineupRetryTimer == nil else { return }
        lineupRetryTimer = scheduler.schedule(after: Self.lineupRetry) { [weak self] in
            self?.lineupRetryTimer = nil
            self?.lineupReloader.request()
        }
    }

    private var needsCompleteLineup: Bool {
        #if os(tvOS)
        wantsCompleteLineup
        #elseif os(iOS)
        // No control of the phone's own player steps through the lineup.
        remoteStepsThroughLineup
        #else
        !scheduleObservers.isEmpty
        #endif
    }

    /// Reloads the channel list and the collections.
    func loadLineup() async {
        let requested = askedRevision
        let asked = generation
        let sequence = beginRead()
        defer { endRead(sequence) }
        do {
            let firstPage = usesLiveGuide && !needsCompleteLineup ? service.firstPage : nil
            let fetch = firstPage ?? service.channels
            async let channelList = fetch()
            async let collectionList = service.collections(false)
            let (channelAnswer, collectionAnswer) = try await (channelList, collectionList)
            guard asked == generation else { return }
            guard sequence > lastLineupRead else { return }
            guard channelAnswer.lineupRevision == collectionAnswer.lineupRevision,
                  requested == askedRevision || channelAnswer.lineupRevision == askedRevision else {
                retryLineup()
                return
            }
            // A guide read can finish after the player has requested
            // its complete lineup. Never replace that list with a partial one.
            guard firstPage == nil || !needsCompleteLineup else { return }
            lastLineupRead = sequence
            lineupHasMore = channelAnswer.page?.hasMore == true
            channels = channelAnswer.items.filter(\.supportsPlayback)
            collections = collectionAnswer.items
            // Only lists that were read make their revision the held one.
            lineupRevision = channelAnswer.lineupRevision
            #if os(tvOS)
            // The rows of recent channels are there without live channels too.
            stream.lineupChanged(to: channelAnswer.lineupRevision)
            #elseif os(iOS)
            if usesLiveGuide { stream.lineupChanged(to: channelAnswer.lineupRevision) }
            #endif
            askedRevision = nil
            lineupRetryTimer?.cancel()
            lineupRetryTimer = nil
            lineupLoaded = true
            overlayFavorites(readStarted: sequence)
            #if os(tvOS)
            if stream.channel == nil {
                dropWaitingSteps()
            } else if pendingSteps.count != 0 {
                stepChannel(0)
            }
            #endif
            if case .collection(let id) = filter, !collections.contains(where: { $0.id == id }) {
                filter = .all
                guideReloader.requestNow()
                // Also when the first read, for that collection, is still on
                // its way: its answer is dropped, so ask for this filter.
                if onNow != nil || onNowLoad != .idle { onNowReloader.requestNow() }
            }
            if manageableCollections != nil { await loadManageableCollections() }
        } catch {
            guard asked == generation else { return }
            handleRefusal(error)
            // The lists are still the old ones, and so is their revision.
            // Answers that name the new one do not ask twice, so ask here.
            if askedRevision != nil || (needsCompleteLineup && (!lineupLoaded || lineupHasMore)
                                       && LiveTVRefusal(error) != .disabled) {
                retryLineup()
            }
        }
    }

    func loadSettings() async {
        let asked = generation
        settingsReadsStarted &+= 1
        let read = settingsReadsStarted
        let write = channelWriteRevision
        // Only a newer successful read supersedes this answer.
        guard var answer = try? await service.readSettings(), !Task.isCancelled,
              asked == generation, read > lastAppliedSettingsRead else { return }
        lastAppliedSettingsRead = read
        // A tune saved during the read wins over its channel, but the
        // server's other settings still apply.
        if channelWriteRevision != write { answer.lastChannelId = settings.lastChannelId }
        #if os(macOS)
        if settings.lastChannelId != answer.lastChannelId { clearSavedChannel() }
        #endif
        settings = answer
    }

    /// Every collection the profile could show, for the manage view.
    func loadManageableCollections() async {
        manageRead &+= 1
        let asked = manageRead
        do {
            let answer = try await service.collections(true)
            guard asked == manageRead else { return }
            manageableCollections = answer.items
        } catch {
            guard asked == manageRead else { return }
            if manageableCollections == nil { manageableCollections = [] }
            handleRefusal(error)
        }
    }

    func closeManageableCollections() {
        manageRead &+= 1
        manageableCollections = nil
    }

    func tuneScheduledChannel(_ id: String) async throws -> LiveTVTune {
        try await service.tune(id)
    }

    /// One program whole, with the catalog item its slot plays.
    func program(_ id: String) async throws -> LiveTVProgram {
        do {
            return try await service.program(id)
        } catch {
            handleRefusal(error)
            throw error
        }
    }

    #if os(iOS) || os(tvOS)
    /// A channel as the server has it now, which says whether it can be played.
    /// What was read before stands in when there is no answer.
    func findChannel(_ id: String) async -> LiveTVChannel? {
        do {
            return try await service.channel(id)
        } catch {
            return LiveTVRefusal(error) == nil ? channel(id) : nil
        }
    }
    #endif

    /// A channel by id, also one the profile hid from its own lists.
    func resolveChannel(_ id: String) async -> LiveTVChannel? {
        if let known = channel(id) { return known }
        guard let channel = try? await service.channel(id), channel.supportsPlayback else { return nil }
        return channel
    }

    // MARK: Guide window

    func setFilter(_ next: Filter, group: String? = nil) {
        guard filter != next || listing.group != group else {
            if guideLoad == .failed { guideReloader.requestNow() }
            return
        }
        let changedGroup = listing.group != group
        listing.group = group
        listing.offset = 0
        filter = next
        reloadListing(scopeChanged: changedGroup)
    }

    /// Narrows whatever else is chosen to channels showing `kind` now.
    func setKind(_ kind: LiveTVProgramKind?) {
        guard listing.kind != kind else { return }
        listing.kind = kind
        listing.offset = 0
        reloadListing(scopeChanged: true)
    }

    func search(_ text: String) {
        let terms = LiveTVListing.terms(text)
        guard listing.search != terms else { return }
        listing.search = terms
        listing.offset = 0
        reloadListing()
    }

    /// A row near the end of the visible list requests another slice. Go
    /// through the refresh queue so an older page can never replace a refresh.
    func loadMore(_ view: LiveTVGuideViewChoice, retry: Bool = false, earlier: Bool = false) {
        guard usesLiveGuide, !loadingMore.contains(view), retry || !moreFailed.contains(view) else { return }
        // The rows on screen are about to go.
        guard !(view == .onNow ? onNowOpensAtTop : guideOpensAtTop) else { return }
        if view == .fullGuide { seeksGuideRows = false }
        let start = view == .onNow ? onNow?.startOffset : guide?.startOffset
        let hasMore = view == .onNow ? onNow?.hasMoreChannels : guide?.hasMoreChannels
        guard earlier ? (start ?? 0) > 0 : hasMore == true else { return }
        moreFailed.remove(view)
        pendingPage[view] = earlier ? .prepend : .append
        loadingMore.insert(view)
        if view == .onNow { onNowReloader.requestNow() } else { guideReloader.requestNow() }
    }

    /// Reads the rows around a channel that is not among them yet, so a
    /// lineup of thousands opens where the viewer is. A channel outside the
    /// current filter or search leaves the list at its start.
    private func opening<Rows>(
        around id: String?, in asked: LiveTVListing, plain: LiveTVListing?,
        read: (LiveTVListing?) async throws -> Rows
    ) async throws -> Rows {
        #if os(tvOS)
        let mayOpenAround = true
        #else
        // A search opens on its best match.
        let mayOpenAround = asked.search.isEmpty
        #endif
        if let id, plain != nil, mayOpenAround {
            do {
                return try await read(asked.opened(around: id))
            } catch where LiveTVRefusal(error) == .notFound {}
        }
        return try await read(plain)
    }

    private func clearPageRequests() {
        guideRetryTimer?.cancel()
        guideVisible = 0..<0
        noteSearch(partial: false, in: .onNow)
        listingRevision &+= 1
        loadingMore.removeAll()
        moreFailed.removeAll()
        pendingPage.removeAll()
    }

    func clearFilters() {
        let changedScope = listing.completeScope != nil
        listing = LiveTVListing()
        filter = .all
        reloadListing(scopeChanged: changedScope)
    }

    private func reloadListing(scopeChanged: Bool = false) {
        #if os(tvOS)
        // A new scope starts at the top. A stopped player's old station can
        // otherwise make clearing a filter fetch thousands of unrelated rows.
        if watchedChannelId == nil { returnChannelID = nil }
        tvOpensAt = nil
        #endif
        if scopeChanged { updateChannelListScope() }
        if usesLiveGuide || scopeChanged {
            clearPageRequests()
            onNow = nil
            guide = nil
            // A response for the old scope is discarded. It cannot finish
            // the hidden page's load when the viewer switches back to it.
            onNowLoad = .idle
            guideLoad = .idle
            guideStale = true
        }
        // The view on screen is read for the new filter now; the other when
        // it is shown.
        if shownView == .onNow {
            onNowLoad = .loading
            onNowReloader.requestNow()
            if windowStart != nil { guideStale = true }
        } else {
            if windowStart != nil { guideLoad = .loading }
            guideReloader.requestNow()
            if onNow != nil || onNowLoad != .idle { onNowStale = true }
        }
    }

    /// Moves the window to the half hour around now, and keeps it there as
    /// the clock moves.
    func showNow() {
        nowRequests &+= 1
        followNow()
    }

    private func followNow() {
        followsNow = true
        holdsGuideWindow = false
        let now = serverNow
        setWindowStart(LiveTVGuideLoader.windowStart(now: now), now: now)
    }

    /// The Guide button: the first channel, at now. The filter stays.
    func resetGuide() {
        returnChannelID = nil
        #if os(tvOS)
        tvOpensAt = nil
        tvPlace = .first
        #endif
        guideResets &+= 1
        let isReading = guideLoad == .loading || (seeksGuideRows && loadingMore.contains(.fullGuide))
        let beginsFurtherDown = (guide?.startOffset ?? 0) > 0
        guard isReading || beginsFurtherDown || guideStale || guide == nil else { return followNow() }
        // A read on its way can be around a channel far down the lineup.
        guideReadsDropped &+= 1
        guideOpensAtTop = true
        guideStale = false
        pendingPage[.fullGuide] = nil
        loadingMore.remove(.fullGuide)
        followNow()
        // Another window, or no guide, has been asked for by now.
        guard isReading || guideLoad != .loading else { return }
        guideLoad = .loading
        guideReloader.requestNow()
    }

    /// The On Now button: the first card. The filter stays.
    func resetOnNow() {
        #if os(tvOS)
        tvOpensAt = nil
        tvPlace = .first
        #endif
        onNowResets &+= 1
        let beginsFurtherDown = (onNow?.startOffset ?? 0) > 0
        // A list that comes up is read, and must not go to the channel playing.
        guard shownView != .onNow || beginsFurtherDown || onNowLoad == .loading || onNowStale || onNow == nil else { return }
        onNowReadsDropped &+= 1
        onNowOpensAtTop = true
        onNowStale = false
        pendingPage[.onNow] = nil
        loadingMore.remove(.onNow)
        if beginsFurtherDown || onNow == nil { onNowLoad = .loading }
        onNowReloader.requestNow()
    }

    /// Earlier or Later: the viewer browses, and the window stays where they
    /// put it until they come back to now.
    func shiftWindow(by interval: TimeInterval) {
        let now = serverNow
        let current = windowStart ?? LiveTVGuideLoader.windowStart(now: now)
        setWindowStart(current.addingTimeInterval(interval), now: now)
        followsNow = windowStart == LiveTVGuideLoader.clampStart(LiveTVGuideLoader.windowStart(now: now), now: now)
    }

    /// Moves a window that follows now once the clock has left its half
    /// hour: on open, when the app comes back, twice a minute while a screen
    /// is up, and when the server's time first becomes known. A window the
    /// viewer browsed to is left alone, until all of it is in the past.
    func followClock() {
        guard followsNow, let windowStart else { return }
        let now = serverNow
        if holdsGuideWindow {
            var isOver = now >= windowStart.addingTimeInterval(LiveTVGuideLoader.window)
            #if os(tvOS)
            isOver = isOver || tvPlace?.hasCome(by: now) == true
            #endif
            guard isOver else { return }
            holdsGuideWindow = false
        }
        let current = LiveTVGuideLoader.windowStart(now: now)
        guard LiveTVGuideLoader.clampStart(current, now: now) != windowStart else { return }
        setWindowStart(current, now: now)
    }

    var canShiftEarlier: Bool {
        guard let windowStart else { return false }
        return LiveTVGuideLoader.clampStart(windowStart.addingTimeInterval(-LiveTVGuideLoader.shift), now: serverNow)
            < windowStart
    }

    var canShiftLater: Bool {
        guard let windowStart else { return false }
        return LiveTVGuideLoader.clampStart(windowStart.addingTimeInterval(LiveTVGuideLoader.shift), now: serverNow)
            > windowStart
    }

    private func setWindowStart(_ start: Date, now: Date) {
        let clamped = LiveTVGuideLoader.clampStart(start, now: now)
        guard clamped != windowStart || guide == nil || guideLoad == .failed else { return }
        windowStart = clamped
        guideLoad = .loading
        guideReloader.requestNow()
    }

    /// Drops the loaded guide and reads it again.
    func reloadGuide() {
        guideReloader.request()
    }

    private func loadGuide() async {
        guard let start = windowStart else { return }
        let asked = generation
        let askedFilter = filter
        let revision = listingRevision
        let dropped = guideReadsDropped
        let askedListing = listing
        let sequence = beginRead()
        defer { endRead(sequence) }
        let page = pendingPage.removeValue(forKey: .fullGuide)
        let opensAtTop = guideOpensAtTop
        let seek: Int? = if case .seek(let place) = page, !opensAtTop, guide?.start == start { place } else { nil }
        let more = !opensAtTop && (page == .append || page == .prepend) && guide?.start == start
        defer {
            if page != nil, asked == generation, revision == listingRevision {
                if start != windowStart {
                    // setWindowStart has already queued the new window.
                    pendingPage[.fullGuide] = .rebuild
                } else if pendingPage[.fullGuide] == nil {
                    loadingMore.remove(.fullGuide)
                }
            }
        }
        var request = LiveTVGuideRequest(
            start: start, end: start.addingTimeInterval(LiveTVGuideLoader.window),
            scope: askedListing.completeScope, includeSummary: true, backdropWidth: backdropWidth
        )
        if usesLiveGuide {
            var count = guide?.rows.count ?? 0
            if page != nil && !more { count += LiveTVListing.pageSize }
            let first = guide?.startOffset ?? 0
            request.listing = seek != nil ? askedListing.range(after: 0, appending: false, from: seek ?? 0)
                : opensAtTop ? askedListing.range(after: 0, appending: false)
                : page == .prepend && more ? askedListing.range(before: first)
                : askedListing.range(after: count, appending: more, from: first)
        }
        // As On Now: only a guide that is being opened goes to a channel, and
        // a refresh reads the rows it has.
        #if os(tvOS)
        let wanted = tvOpensAt
        let opens = !more
        #else
        let wanted = watchedChannelId ?? returnChannelID
        let opens = !more && (opensGuide || guide == nil || returnChannelID != nil)
        #endif
        let locate = opensAtTop || !opens || wanted.map { guide?.row(for: $0) != nil } == true ? nil : wanted
        if !more { opensGuide = false }
        switch askedFilter {
        case .all: break
        case .favorites: request.favoritesOnly = true
        case .collection(let id): request.collectionId = id
        }
        if guide == nil { guideLoad = .loading }
        do {
            let window = try await opening(around: locate, in: askedListing, plain: request.listing) { listing in
                request.listing = listing
                return try await readGuide(request)
            }
            guard asked == generation else { return }
            // The viewer moved on while this read ran; the read after it shows.
            guard revision == listingRevision, start == windowStart, askedFilter == filter, askedListing == listing,
                  dropped == guideReadsDropped else { return }
            // The first window was placed by this device's clock. If the
            // server's time puts now in another half hour, read that one.
            followClock()
            guard start == windowStart else { return }
            if !more, isUnread(window.searchPartial, rows: window.rows.count, in: askedListing),
               let held = guide, !held.rows.isEmpty, held.start == window.start {
                guideStale = false
                guideLoad = .loaded
                noteSearch(partial: true, in: .fullGuide)
                return
            }
            if !more, window.rows.isEmpty, window.startOffset > 0 {
                // As On Now.
                guide = nil
                guideLoad = .loading
                guideReloader.requestNow()
                return
            }
            if more, var held = guide {
                guard held.lineupRevision == window.lineupRevision, held.searchRevision == window.searchRevision else {
                    pendingPage[.fullGuide] = .rebuild
                    guideReloader.requestNow()
                    return
                }
                let seen = Set(held.rows.map(\.id))
                let additions = window.rows.filter { !seen.contains($0.id) }
                held.summaries.merge(window.summaries) { _, latest in latest }
                held.totalChannels = window.totalChannels
                if page == .prepend {
                    held.rows.insert(contentsOf: additions, at: 0)
                    held.startOffset = window.startOffset
                } else {
                    held.rows.append(contentsOf: additions)
                    held.hasMoreChannels = !additions.isEmpty && window.hasMoreChannels
                }
                guide = held
            } else {
                guide = window
            }
            moreFailed.remove(.fullGuide)
            #if !os(tvOS)
            // A channel outside the filter must not move the grid when it joins later.
            if !more, let returning = returnChannelID, window.row(for: returning) == nil { returnChannelID = nil }
            #endif
            #if os(iOS)
            // The grid opens on the channel these rows were read around.
            if window.startOffset > 0, !more, let locate { returnChannelID = locate }
            #elseif os(tvOS)
            if !more, tvOpensAt == wanted { tvOpensAt = nil }
            #endif
            if opensAtTop {
                guideOpensAtTop = false
                guideTopReads &+= 1
            }
            guideFilter = askedFilter
            guideStale = false
            guideLoad = .loaded
            noteSearch(partial: window.searchPartial, in: .fullGuide)
            overlayFavorites(readStarted: sequence)
            note(lineupRevision: window.lineupRevision, readBy: .fullGuide)
        } catch {
            guard asked == generation else { return }
            guard revision == listingRevision, start == windowStart, askedFilter == filter, askedListing == listing,
                  dropped == guideReadsDropped else { return }
            if locate != nil { opensGuide = true }
            // The rows held stay, and can be read on from. Guide asks again.
            if opensAtTop { guideOpensAtTop = false }
            if page != nil {
                if !more, seek == nil { guideLoad = .failed }
                moreFailed.insert(.fullGuide)
                #if os(tvOS)
                retryGuideRows()
                #endif
                handleRefusal(error)
                return
            }
            if LiveTVRefusal(error) == .notFound, case .collection = askedFilter {
                // The collection left the profile's lineup under the read.
                filter = .all
                lineupReloader.requestNow()
                guideReloader.requestNow()
                return
            }
            // Rows read for another filter are not this filter's.
            if guideFilter != askedFilter { guide = nil }
            guideLoad = .failed
            handleRefusal(error)
        }
    }

    // MARK: Revisions and events

    /// A revision read from a guide or a tune answer. Another than the one
    /// the lists were read under means they are stale.
    func note(lineupRevision revision: String, readBy view: LiveTVGuideViewChoice? = nil) {
        guard lineupLoaded, !revision.isEmpty, revision != lineupRevision, revision != askedRevision else { return }
        // The held revision stays the one the lists were read under until
        // the new lists arrive, so a failed read is not taken for current.
        askedRevision = revision
        lineupReloader.request()
        refreshViews(justRead: view)
    }

    /// A tune answered: its `server_time` keeps the clock current.
    func note(serverTime: Date, receivedAt: Date) {
        clock.note(serverTime: serverTime, receivedAt: receivedAt)
    }

    func handle(_ event: LiveTVEvent) {
        if case .sessionEnded(let id, let reason) = event.kind {
            #if os(iOS) || os(tvOS)
            stream.ended(id: id, reason: reason)
            #endif
            return
        }
        let decision = LiveTVEventDecision.decide(event, heldRevision: lineupRevision)
        if decision.reloadLineup {
            // The lists are asked for under the event's revision, so an
            // answer that carries it does not ask for everything again.
            if let revision = event.lineupRevision, !revision.isEmpty { askedRevision = revision }
            lineupReloader.request()
            // A grant given or taken away changes the lineup too.
            service.refreshCapability()
        }
        if decision.reloadGuide {
            refreshWatchedChannel()
            // The view on screen is read again; the other goes stale.
            refreshViews()
        }
        if decision.verifyTune { notify(.verify) }
        if decision.scheduleMayHaveChanged { notify(.mayHaveChanged(lineupChanged: decision.lineupChanged)) }
    }

    private func handleRefusal(_ error: Error) {
        switch LiveTVRefusal(error) {
        case .disabled:
            LiveTVFeatureStore.shared.noteRefusal(error)
        case .notFound:
            // "Withheld" and "missing" read the same: refresh the lineup.
            lineupReloader.request()
        case .invalidCursor, nil:
            break
        }
    }

    // MARK: Writes

    /// Marks or unmarks a channel as a favorite. The star flips at once and
    /// flips back if the server refuses. Writes go out one after the other,
    /// so two quick presses on one star end where the second left it.
    func setFavorite(channelId: String, favorite: Bool) async {
        // The server refuses the marks of a phone's profile on loan.
        guard TokenStore.shared.temporaryOwnerSnapshot == nil else { return }
        let mark = PendingFavorite(favorite: favorite)
        pendingFavorites[channelId] = mark
        applyFavorite(channelId: channelId, favorite: favorite)
        let asked = generation
        let earlier = favoriteWrites
        let write = Task { @MainActor [weak self] in
            await earlier?.value
            await self?.writeFavorite(channelId: channelId, mark: mark, asked: asked)
        }
        favoriteWrites = write
        await write.value
    }

    private func writeFavorite(channelId: String, mark: PendingFavorite, asked: Int) async {
        let favorite = mark.favorite
        guard asked == generation else { return }
        do {
            try await service.setFavorite(channelId, favorite)
            guard asked == generation else { return }
            // A later press on the same star owns the mark now.
            guard pendingFavorites[channelId]?.id == mark.id else { return }
            // Answers asked for before this point may predate the write.
            pendingFavorites[channelId]?.writtenAt = readSequence
            await reloadAfterOwnWrite()
        } catch {
            guard asked == generation else { return }
            guard pendingFavorites[channelId]?.id == mark.id else { return }
            pendingFavorites[channelId] = nil
            applyFavorite(channelId: channelId, favorite: !favorite)
            actionFailure = .favorite
            handleRefusal(error)
            // A timed-out write may have succeeded. Reconcile every view
            // with the server, including the list in the player.
            await reloadAfterOwnWrite()
        }
    }

    /// Puts the viewer's own recent marks over an answer that was asked for
    /// before their writes finished: such an answer may not know them, and
    /// taking it as it is would bounce the star off and on again.
    func overlayFavorites(readStarted sequence: Int) {
        for (channelId, pending) in pendingFavorites {
            if let writtenAt = pending.writtenAt, sequence > writtenAt { continue }
            applyFavorite(channelId: channelId, favorite: pending.favorite)
        }
    }

    private func applyFavorite(channelId: String, favorite: Bool) {
        #if os(tvOS)
        stream.rows.mark(channelId, favorite: favorite)
        #endif
        if let index = channels.firstIndex(where: { $0.id == channelId }), channels[index].favorite != favorite {
            channels[index].favorite = favorite
        }
        if let index = guide?.rows.firstIndex(where: { $0.channel.id == channelId }),
           guide?.rows[index].channel.favorite != favorite {
            guide?.rows[index].channel.favorite = favorite
        }
        if let index = onNow?.items.firstIndex(where: { $0.channel.id == channelId }),
           onNow?.items[index].channel.favorite != favorite {
            onNow?.items[index].channel.favorite = favorite
        }
        if let index = lineupOnNow?.items.firstIndex(where: { $0.channel.id == channelId }),
           lineupOnNow?.items[index].channel.favorite != favorite {
            lineupOnNow?.items[index].channel.favorite = favorite
        }
    }

    /// Hides a collection from the profile's own lists and offers Undo.
    func hideCollection(_ collection: LiveTVCollection) async {
        let asked = generation
        do {
            try await service.setCollectionHidden(collection.id, true)
            guard asked == generation else { return }
            if filter == .collection(collection.id) { filter = .all }
            hiddenCollection = HiddenCollection(collection: collection)
            await reloadAfterOwnWrite()
        } catch {
            guard asked == generation else { return }
            actionFailure = .collection
            handleRefusal(error)
        }
    }

    /// Takes back the hide Undo was offered for.
    func undoHide() async {
        guard let hidden = hiddenCollection else { return }
        hiddenCollection = nil
        let asked = generation
        do {
            try await service.setCollectionHidden(hidden.collection.id, false)
            guard asked == generation else { return }
            await reloadAfterOwnWrite()
        } catch {
            guard asked == generation else { return }
            actionFailure = .undoHide(name: hidden.collection.name)
        }
    }

    /// Shows or hides a collection from the manage view.
    func setCollectionHidden(_ collection: LiveTVCollection, hidden: Bool) async {
        let asked = generation
        do {
            try await service.setCollectionHidden(collection.id, hidden)
            guard asked == generation else { return }
            if hidden, filter == .collection(collection.id) { filter = .all }
            if hiddenCollection?.id == collection.id { hiddenCollection = nil }
            await reloadAfterOwnWrite()
        } catch {
            guard asked == generation else { return }
            actionFailure = .collection
            handleRefusal(error)
        }
    }

    /// A write moved this profile's revision and ended its cursors: reload
    /// once. The lists then hold the new revision, so the write's own
    /// `tv.collections_changed` on another connection changes nothing here.
    private func reloadAfterOwnWrite() async {
        await loadLineup()
        refreshViews(now: true)
    }

    /// Remembers the channel this device tuned, unless it already holds it.
    func rememberChannel(_ channelId: String) async {
        let asked = generation
        do {
            if settings.lastChannelId != channelId {
                #if os(macOS)
                // The tune already happened. Retire the old tap before the
                // write, but keep the saved choice if persistence fails.
                cancelPendingWatch()
                #endif
                try await service.writeLastChannel(channelId)
                guard asked == generation else { return }
                settings.lastChannelId = channelId
                channelWriteRevision &+= 1
            }
            #if os(macOS)
            // Only a scheduled tune can reach the dwell timer on Mac.
            let name = channel(channelId)?.displayName
                ?? (verifiedStartChannel?.id == channelId ? verifiedStartChannel?.name : nil)
            clearSavedChannel()
            verifiedStartChannel = (channelId, name)
            #endif
        } catch {
            // Only a convenience: the next tune writes it again.
        }
    }

    /// Resolve the choice when Watch runs. The saved station can become
    /// available between drawing the button and handling the tap.
    func resolveStartChannel() async -> LiveTVChannel? {
        #if os(macOS)
        watchRequest &+= 1
        let request = watchRequest
        if actionFailure == .watch { actionFailure = nil }
        guard let id = startChannelId else {
            actionFailure = .watch
            return nil
        }
        if let known = channel(id) { return known }

        // A guide refresh can replace the read, but only another tap, tune
        // or change of viewer or saved station replaces the playback request.
        var read = verifySavedChannel(id)
        while true {
            let answer = await read.value
            guard request == watchRequest, settings.lastChannelId == id,
                  !Task.isCancelled, let latest = savedChannelRead else { return nil }
            if read == latest {
                if answer == nil { actionFailure = .watch }
                return answer
            }
            read = latest
        }
        #else
        guard let id = startChannelId else { return nil }
        return await resolveChannel(id) ?? channels.first
        #endif
    }

    #if os(macOS)
    // A hidden station may have no row in either guide. Retain only its
    // display name alongside the ID. Watch still revalidates before tuning.
    private var verifiedStartChannel: (id: String, name: String?)?
    @ObservationIgnored private var watchRequest = 0
    @ObservationIgnored private var savedChannelRead: Task<LiveTVChannel?, Never>?

    private func clearSavedChannel() {
        cancelPendingWatch()
        verifiedStartChannel = nil
    }

    private func cancelPendingWatch() {
        watchRequest &+= 1
        savedChannelRead?.cancel()
        savedChannelRead = nil
    }

    private func verifySavedChannel(_ id: String) -> Task<LiveTVChannel?, Never> {
        savedChannelRead?.cancel()
        let asked = generation
        let read = Task<LiveTVChannel?, Never> { [weak self] in
            guard let self, !Task.isCancelled else { return nil }
            do {
                let answer = try await service.channel(id)
                guard !Task.isCancelled, asked == generation, settings.lastChannelId == id else { return nil }
                guard answer.id == id, answer.supportsPlayback else {
                    verifiedStartChannel = nil
                    return nil
                }
                verifiedStartChannel = (id, answer.displayName)
                return answer
            } catch {
                // A temporary outage says nothing about the last successful tune.
                guard !Task.isCancelled, asked == generation, settings.lastChannelId == id else { return nil }
                if [.notFound, .disabled].contains(LiveTVRefusal(error)) {
                    verifiedStartChannel = nil
                    handleRefusal(error)
                }
                return nil
            }
        }
        savedChannelRead = read
        return read
    }
    #endif

    /// The channel Watch opens with no channel named: the one this device
    /// tuned last, else the first listed.
    var startChannelId: String? {
        #if os(macOS)
        if let id = settings.lastChannelId, verifiedStartChannel?.id == id || channel(id) != nil { return id }
        return channels.first(where: \.listed)?.id
        #else
        settings.lastChannelId ?? channels.first(where: \.listed)?.id
        #endif
    }

    var startChannelName: String? {
        guard let id = startChannelId else { return nil }
        if let known = channel(id) { return known.displayName }
        #if os(macOS)
        if verifiedStartChannel?.id == id { return verifiedStartChannel?.name }
        #endif
        return nil
    }
}
