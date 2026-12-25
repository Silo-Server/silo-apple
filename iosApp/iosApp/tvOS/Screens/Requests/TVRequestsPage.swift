#if os(tvOS)
import SwiftUI

/// Which rows a `TVRequestsPage` shows.
enum TVRequestsPageMode {
    /// The Requests page the profile menu opens under the top bar: the
    /// user's requests, then the discover carousels.
    case hub
    /// The user's requests grouped In progress / Needs you / Available.
    case mine
}

/// The Requests page in the Skyline layout Home and the library tabs use:
/// an ambient backdrop and a passive focus marquee that preview the focused
/// card — including its request status and stage track — over native
/// vertically scrolling rows in the bottom band.
///
/// Focus follows `docs/tvos-focus.md`: the focus engine owns movement
/// through stable card buttons; the page's `@FocusState` only seeds entry
/// and restores the last card, and the sole directional interception is Up
/// from the first row to the top bar.
struct TVRequestsPage: View {
    @Environment(\.locale) private var locale
    let mode: TVRequestsPageMode
    /// Shell hand-down token: claims the first card on tab entry.
    var focusRequest: Int = 0
    var isTopMenuFocused: Bool = false
    /// Up from the first row. Nil on pushed pages, which have no top bar.
    var onTopMenuFocusRequest: (() -> Void)? = nil

    @State private var hub = RequestsHubViewModel()
    @State private var mine = MyRequestsViewModel()
    @State private var marquee = TVFocusMarqueeModel()
    @State private var hasLoaded = false
    /// Last focused card, restored when the page returns from a detail push.
    @State private var lastFocusedKey: String?
    @State private var pendingEntryRequest: Int?
    /// The failed request waiting on the remove confirmation.
    @State private var pendingRemoval: MediaRequest?
    @State private var appliedEntryRequest = 0
    @Environment(AppRouter.self) private var router

    var body: some View {
        RequestsAccessGate(onBack: onTopMenuFocusRequest) { authorizedContent }
    }

    @ViewBuilder private var authorizedContent: some View {
        // The layout and the focus observer share one snapshot of the rows.
        let rows = self.rows
        Group {
            if rows.isEmpty {
                placeholder
            } else {
                FocusedFeed(
                    rows: rows,
                    context: FeedContext(router: ObjectIdentifier(router), locale: locale),
                    lastFocusedKey: $lastFocusedKey,
                    onFocus: { preview($0, in: rows) }
                ) { focus in
                    feed(rows, focus: focus)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await load() }
        .onChange(of: RequestsEventBus.shared.lastUpdate) { _, update in
            guard let update else { return }
            // Only the model this page shows; the others stay unread.
            switch mode {
            case .hub: hub.applyRequestUpdate(update)
            case .mine: mine.applyRequestUpdate(update)
            }
        }
        .onChange(of: RequestsEventBus.shared.lastRemoval) { _, removed in
            // The mine model reads its list again after its own remove.
            guard let removed, mode == .hub else { return }
            hub.applyRemoval(removed)
        }
        .onChange(of: RequestsEventBus.shared.lastTitleState) { _, update in
            // Only discover cards carry a title's follow state.
            guard let update, mode == .hub else { return }
            hub.applyTitleState(update)
        }
        .overlay(alignment: .bottomLeading) {
            if let message = mine.actionErrorMessage ?? mine.notice {
                Text(message)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.siloOnSurface)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(Capsule().fill(Color.siloGlassStrong))
                    .padding(.leading, SiloTheme.Skyline.safeAreaX)
                    .padding(.bottom, 40)
                    .allowsHitTesting(false)
            }
        }
        .requestRemoveConfirmation($pendingRemoval) { record in
            Task { await mine.remove(record, refresh: actionRefresh) }
        }
        .onChange(of: focusRequest) { _, request in requestEntryFocus(request) }
        .onChange(of: rows.map(\.items)) { _, _ in
            refreshMarquee()
            if let pending = pendingEntryRequest { requestEntryFocus(pending) }
        }
    }

    // MARK: - Placeholder states

    @ViewBuilder
    private var placeholder: some View {
        if !hasLoaded {
            TVFeedLoadingView.requests
                .tvPageFocusOwner(
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: AppLanguage.string(.requestsLoadingSpoken),
                    onMoveUp: onTopMenuFocusRequest
                )
        } else if let error = loadError {
            ErrorView(state: error, onRetry: { Task { await retry() } })
                // Boundary only: Up from the error reaches the top bar.
                .onMoveCommand { direction in
                    if direction == .up { onTopMenuFocusRequest?() }
                }
        } else {
            EmptyStateView(icon: emptyIcon, title: emptyTitle, subtitle: emptySubtitle)
                .tvPageFocusOwner(
                    focusRequest: focusRequest,
                    isTopMenuFocused: isTopMenuFocused,
                    accessibilityLabel: emptyTitle,
                    onMoveUp: onTopMenuFocusRequest
                )
        }
    }

    private var loadError: ErrorState? {
        switch mode {
        case .hub: hub.error
        case .mine: mine.error
        }
    }

    private var emptyIcon: String { "tray" }

    private var emptyTitle: String {
        switch mode {
        case .hub: AppLanguage.string(.requestsEmpty)
        case .mine: AppLanguage.string(.requestsMineEmptyTitle)
        }
    }

    private var emptySubtitle: String {
        switch mode {
        case .hub: AppLanguage.string(.requestsEmptyBody)
        case .mine: AppLanguage.string(.requestsMineEmptyBody)
        }
    }

    // MARK: - Rows

    /// Rows appear together once every read for the page has answered, so
    /// the first row never changes under a focused card.
    private var rows: [TVRequestRow] {
        guard hasLoaded else { return [] }
        switch mode {
        case .hub:
            var rows: [TVRequestRow] = []
            if !hub.myRequests.isEmpty {
                rows.append(TVRequestRow(
                    id: "mine",
                    title: AppLanguage.string(.requestsYourRequests),
                    items: hub.myRequests.map { .record($0) }
                ))
            }
            for (index, carousel) in hub.carousels.enumerated() {
                rows.append(TVRequestRow(
                    id: "discover:\(carousel.id)",
                    label: index == 0 ? AppLanguage.string(.requestsHubDiscover) : nil,
                    title: carousel.title,
                    items: carousel.results.map { .result($0) }
                ))
            }
            return rows
        case .mine:
            return mine.buckets.map { entry in
                TVRequestRow(
                    // The id stays the same in every language.
                    id: "bucket:\(entry.bucket)",
                    title: AppLanguage.string(entry.bucket.title),
                    items: entry.requests.map { .record($0) }
                )
            }
        }
    }

    private func load() async {
        switch mode {
        case .hub:
            // Actions on hub cards hold through `mine`; this read settles them.
            await mine.settleHolds { await hub.load() }
        case .mine:
            await mine.load()
        }
        hasLoaded = true
    }

    private func retry() async {
        hasLoaded = false
        await load()
    }

    // MARK: - Feed

    private func feed(_ rows: [TVRequestRow], focus: CardFocus) -> some View {
        ZStack(alignment: .top) {
            TVSkylineBackdrop(model: marquee)

            rowBand(rows, focus: focus)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(edges: .bottom)

            TVSkylineMarquee(model: marquee, scale: .home)
                .offset(y: SiloTheme.Skyline.landingContentVerticalOffset)
        }
        .onAppear {
            marquee.resume()
            seedMarquee()
            requestEntryFocus(focusRequest)
            restoreLastFocus(focus)
        }
        .onDisappear { marquee.suspend() }
    }

    private typealias CardFocus = FocusState<String?>.Binding

    private struct FeedContext: Equatable {
        let router: ObjectIdentifier
        let locale: Locale
    }

    /// Keep focus local to the feed. A move updates the marquee and the
    /// shell's Up handoff without projecting the catalog or rebuilding
    /// its cards. A change to the rows supplies a new content closure.
    private struct FocusedFeed<Content: View>: View {
        let rows: [TVRequestRow]
        let context: FeedContext
        @Binding var lastFocusedKey: String?
        let onFocus: (String) -> Void
        @ViewBuilder let content: (CardFocus) -> Content

        @FocusState private var key: String?
        private let inputs = TVFocusInputs()

        var body: some View {
            TVFocusContent(inputs: inputs, context: context) {
                content($key)
            }
            .equatable()
            .onChange(of: key) { _, key in
                guard let key else { return }
                lastFocusedKey = key
                onFocus(key)
            }
            .preference(key: TVPageFocusBelowFirstRowKey.self, value: isBelowFirstRow)
        }

        // Recheck the key against the current rows in case a request moved
        // or disappeared while the shell had focus (#1152).
        private var isBelowFirstRow: Bool {
            guard let lastFocusedKey,
                  let index = rows.firstIndex(where: { $0.contains(key: lastFocusedKey) }) else { return false }
            return index > 0
        }
    }

    /// The Skyline row band: native vertical scrolling clipped to the lower
    /// half, so rows appear from the same bottom area as Home.
    private func rowBand(_ rows: [TVRequestRow], focus: CardFocus) -> some View {
        GeometryReader { proxy in
            let bandHeight = proxy.size.height * SiloTheme.Skyline.rowBandHeightFraction
            let bandTop = min(
                proxy.size.height,
                max(0, proxy.size.height - bandHeight + SiloTheme.Skyline.landingContentVerticalOffset)
            )
            let visibleBandHeight = max(0, proxy.size.height - bandTop)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: SiloTheme.Skyline.rowBandPreviewSpacing) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        rowView(row, isFirstRow: index == 0, focus: focus)
                            .fixedSize(horizontal: false, vertical: true)
                            .id(row.id)
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, max(0, visibleBandHeight - SiloTheme.Skyline.rowBandBottomInset))
            }
            .scrollTargetBehavior(.viewAligned)
            // Initial resolution lands on the first card; `.automatic`
            // keeps row-to-row movement geometric once inside.
            .defaultFocus(
                focus,
                rows.first.flatMap { row in row.items.first.map { row.key(for: $0) } },
                priority: isTopMenuFocused || onTopMenuFocusRequest == nil ? .userInitiated : .automatic
            )
            .onScrollPhaseChange { _, phase in
                marquee.setBackdropDeferred(phase != .idle)
            }
            .modifier(TVMenuEntryScroll(
                request: appliedEntryRequest,
                isTopMenuFocused: isTopMenuFocused,
                onReady: { claimEntryFocus($0, focus: focus) }
            ))
            .frame(width: proxy.size.width, height: visibleBandHeight, alignment: .topLeading)
            .clipped()
            .padding(.top, bandTop)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }

    private func rowView(_ row: TVRequestRow, isFirstRow: Bool, focus: CardFocus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RequestsSectionHeader(label: row.label, title: row.title)
                .padding(.horizontal, SiloTheme.Skyline.safeAreaX)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 40) {
                    ForEach(row.items) { item in
                        card(item, key: row.key(for: item), focus: focus)
                    }
                }
                .padding(.horizontal, SiloTheme.Skyline.safeAreaX)
                .padding(.vertical, SiloTheme.Skyline.rowBandCardVerticalPadding + 12)
            }
            .scrollClipDisabled()
        }
        .focusSection()
        // The page's single directional interception: Up from the first
        // row crosses to the top bar. Attached to every row so a row
        // becoming first never changes the focused subtree's structure.
        .onMoveCommand { direction in
            if direction == .up, isFirstRow { onTopMenuFocusRequest?() }
        }
    }

    @ViewBuilder
    private func card(_ item: TVRequestItem, key: String, focus: CardFocus) -> some View {
        switch item {
        case .record(let record):
            RequestMediaCard(record: record, onTap: { router.openRequestRecord(record) })
                .cardWidth(SiloTheme.Skyline.densePosterCardWidth)
                .focused(focus, id: key)
                .tvCardMenu {
                    var actions: [TVCardMenuAction] = []
                    if mine.canCancel(record) {
                        actions.append(TVCardMenuAction(
                            title: AppLanguage.string(.requestsActionCancel, locale: locale),
                            systemImage: "xmark.circle", isDestructive: true
                        ) {
                            Task { await mine.cancel(record, refresh: actionRefresh) }
                        })
                    }
                    if mine.canRemove(record) {
                        actions.append(TVCardMenuAction(
                            title: AppLanguage.string(.requestsRowRemoveRequest, locale: locale),
                            systemImage: "trash", isDestructive: true
                        ) {
                            pendingRemoval = record
                        })
                    }
                    return actions
                }
        case .result(let result):
            RequestMediaCard(result: result, onTap: { router.openRequestResult(result) })
                .cardWidth(SiloTheme.Skyline.densePosterCardWidth)
                .focused(focus, id: key)
        }
    }

    /// The read that settles a cancel or remove: none on the mine page,
    /// whose model reads its own list, and the hub's read on the hub.
    private var actionRefresh: (() async -> Bool)? {
        mode == .mine ? nil : { await hub.load() }
    }

    // MARK: - Focus

    /// Entry focus → the first row's first card, after the band scrolls to
    /// the top. A token that arrives before rows exist waits; one that
    /// arrives while the top menu holds focus is dropped.
    private func requestEntryFocus(_ request: Int) {
        guard request > 0 else { return }
        guard !rows.isEmpty else {
            pendingEntryRequest = request
            return
        }
        pendingEntryRequest = nil
        if isTopMenuFocused { return }
        guard request != appliedEntryRequest else { return }
        appliedEntryRequest = request
    }

    private func claimEntryFocus(_ request: Int, focus: CardFocus) {
        guard !isTopMenuFocused,
              appliedEntryRequest == request,
              let row = rows.first,
              let item = row.items.first else { return }
        focus.wrappedValue = row.key(for: item)
    }

    /// Returning from a pushed detail: put focus back on the launching card
    /// when the engine didn't already.
    private func restoreLastFocus(_ focus: CardFocus) {
        guard let lastFocusedKey, focus.wrappedValue == nil, !isTopMenuFocused else { return }
        DispatchQueue.main.async {
            if focus.wrappedValue == nil, rows.contains(where: { $0.contains(key: lastFocusedKey) }) {
                focus.wrappedValue = lastFocusedKey
            }
        }
    }

    // MARK: - Marquee

    private func preview(_ key: String, in rows: [TVRequestRow]) {
        guard let (row, item) = locate(key, in: rows) else { return }
        marquee.preview(Self.marqueeContent(item, row: row), neighborBackdropURLs: neighborBackdrops(of: item, in: row))
    }

    private func seedMarquee() {
        guard marquee.content == nil, let row = rows.first, let item = row.items.first else { return }
        marquee.seed(Self.marqueeContent(item, row: row))
    }

    /// The rows changed: keep the previewed card, rebuilt from the new rows,
    /// while it is still there; otherwise start over from the first card.
    private func refreshMarquee() {
        for row in rows {
            for item in row.items where Self.marqueeId(item, row: row) == marquee.content?.id {
                marquee.replaceContent(Self.marqueeContent(item, row: row))
                return
            }
        }
        if marquee.content != nil { marquee.clearSelection() }
        seedMarquee()
    }

    private static func marqueeId(_ item: TVRequestItem, row: TVRequestRow) -> String { "\(row.id)#\(item.id)" }

    private func locate(_ key: String, in rows: [TVRequestRow]) -> (TVRequestRow, TVRequestItem)? {
        for row in rows {
            if let item = row.item(for: key) {
                return (row, item)
            }
        }
        return nil
    }

    private func neighborBackdrops(of item: TVRequestItem, in row: TVRequestRow) -> [String] {
        guard let index = row.items.firstIndex(where: { $0.id == item.id }) else { return [] }
        let radius = SiloTheme.Skyline.marqueeNeighborBackdropPrefetchRadius
        return row.items.indices
            .clamped(to: (index - radius)..<(index + radius + 1))
            .filter { $0 != index }
            .compactMap { RequestImageURL.build(row.items[$0].backdropPath, size: .backdrop) }
    }

    static func marqueeContent(_ item: TVRequestItem, row: TVRequestRow) -> TVMarqueeContent {
        var meta: [String] = []
        if let year = item.year, year > 0 { meta.append(LocaleFormat.integer(year)) }
        meta.append(item.mediaType.displayName)
        let progress: RequestProgress?
        let statusText: String?
        var rating: DisplayRating?
        switch item {
        case .record(let record):
            meta.append(AppLanguage.string(.requestsRequestedOn(record.createdAt.formatted(.dateTime.month(.abbreviated).day().locale(AppLanguage.formattingLocale)))))
            let recordProgress = RequestProgress(record: record)
            progress = recordProgress
            statusText = RequestRowCopy.status(record, progress: recordProgress)
        case .result(let result):
            // Like the detail page: a title that can't be requested has no
            // track to show.
            progress = RequestProgress(availability: result.availability, request: result.request)
                .flatMap { progress in
                    if case .unavailable = progress.display { return nil }
                    return progress
                }
            statusText = progress?.longLabel
            rating = DisplayRating.tmdb(result.voteAverage)
        }
        return TVMarqueeContent(
            id: marqueeId(item, row: row),
            contentId: nil,
            rowId: row.id,
            eyebrow: row.title,
            title: item.title,
            logoUrl: nil,
            badges: [],
            metaParts: meta,
            rating: rating,
            trailingMetaParts: [],
            runtimeMetaIndex: meta.count,
            runtimeText: nil,
            synopsis: item.overview,
            backdropUrl: RequestImageURL.build(item.backdropPath, size: .backdrop),
            backdropThumbhash: nil,
            fallbackArtworkUrl: RequestImageURL.build(item.posterPath, size: .poster),
            fallbackArtworkThumbhash: nil,
            fallbackArtworkAspect: .poster,
            baseOverlayData: nil,
            contentRatingBadge: nil,
            progressUpdatedAt: nil,
            prefersLastUsedPlaybackMetadata: false,
            isEpisode: false,
            protectsEpisodeImages: false,
            seriesContextId: nil,
            seriesContextSeasonNumber: nil,
            requestProgress: progress,
            requestStatusText: statusText
        )
    }
}

// MARK: - Row model

struct TVRequestRow: Identifiable {
    let id: String
    var label: String? = nil
    let title: String
    let items: [TVRequestItem]

    /// Page-unique focus key: the same title can sit in two rows.
    func key(for item: TVRequestItem) -> String { "\(id)|\(item.id)" }

    func item(for key: String) -> TVRequestItem? {
        guard key.hasPrefix("\(id)|") else { return nil }
        return items.first { self.key(for: $0) == key }
    }

    func contains(key: String) -> Bool {
        item(for: key) != nil
    }
}

enum TVRequestItem: Identifiable, Equatable {
    case record(MediaRequest)
    case result(RequestMediaResult)

    var id: String {
        switch self {
        case .record(let record): "request:\(record.id)"
        case .result(let result): "tmdb:\(result.id)"
        }
    }

    var title: String {
        switch self {
        case .record(let r): r.title
        case .result(let r): r.title
        }
    }

    var year: Int? {
        switch self {
        case .record(let r): r.year
        case .result(let r): r.year
        }
    }

    var mediaType: RequestMediaType {
        switch self {
        case .record(let r): r.mediaType
        case .result(let r): r.mediaType
        }
    }

    var overview: String? {
        switch self {
        case .record(let r): r.overview
        case .result(let r): r.overview
        }
    }

    var posterPath: String? {
        switch self {
        case .record(let r): r.posterPath
        case .result(let r): r.posterPath
        }
    }

    var backdropPath: String? {
        switch self {
        case .record(let r): r.backdropPath
        case .result(let r): r.backdropPath
        }
    }
}
#endif
