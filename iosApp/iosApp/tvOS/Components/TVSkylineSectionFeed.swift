#if os(tvOS)
import SwiftUI

/// Shared Skyline landing layout (§6.1): an ambient backdrop, a focus
/// marquee that passively previews the focused card, and native vertically
/// scrolling section rows. Shared by Home, library Browse, For You, and the
/// Watch Party picker so they render identically; only the sections differ.
///
/// Row-to-row movement belongs to the tvOS focus engine and the vertical
/// scroll view. Programmatic focus is reserved for entering the page and
/// returning from detail; ordinary Up/Down movement stays geometric.
struct TVSkylineSectionFeed: View {
    /// Section rows to page through, in order (already filtered to rows
    /// with cards, `hasCards`, and non-featured by the caller). A row may
    /// hold collections instead of titles.
    let sections: [ResolvedSection]
    private let tvRails: [LiveTVHomeRail]
    private let slots: [HomeFeedSlot]
    private let onOpenTV: (LiveTVHomeDestination) -> Void
    /// The app language, so a switch gives the marquee the row's current title.
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    /// Focus hand-down token from the shell — claims the first card on entry.
    var focusRequest: Int = 0
    /// Return token from a card-pushed detail page. Every row receives it, but
    /// only the row that owned focus before the push may reclaim its last card.
    var detailReturnFocusRequest: Int = 0
    /// Whether the top menu currently holds focus. A late content load must
    /// not steal focus while the user is up in the menu.
    var isTopMenuFocused: Bool = false
    /// Up at the first page hands focus to the top bar.
    let onTopMenuFocusRequest: (() -> Void)?
    /// Open a content item (detail) in `libraryId`: the page's library, else
    /// the one library the item's row names.
    let onItemTap: (_ item: SectionItem, _ libraryId: Int?) -> Void
    /// Opens a row's full page from its trailing Explore all card. Home and
    /// library feeds supply it; feeds of rows without a page leave it nil.
    var onExploreAll: ((ResolvedSection) -> Void)? = nil
    /// Optional Home-only action. Library feeds leave this nil.
    var onRemoveFromContinueWatching: ((SectionItem) -> Void)? = nil
    /// Optional Home-only watched-state mutation. Library feeds leave this nil.
    var onSetWatched: ((SectionItem, Bool) async -> Bool)? = nil

    /// Immediate foreground content with a separately delayed backdrop.
    @State private var marqueeModel: TVFocusMarqueeModel
    /// Token handed only to `entryRow` when the shell explicitly enters
    /// content. It is never changed during ordinary row-to-row navigation.
    @State private var contentFocusToken = 0
    /// The row that was first when the token was issued. A row that becomes
    /// first later was not entered, and keeps the card it has.
    @State private var entryRow: String?
    /// Entry tokens that arrived before any row mounted — sections load
    /// async, so the initial hand-down would land on nothing.
    @State private var pendingFocusRequest: Int?
    @State private var lastAppliedRequest = 0
    /// The row that owns card focus or its context-menu dismissal flow. Unlike
    /// the marquee preview, this is cleared when focus moves into chrome.
    @State private var restorationOwner = TVRowRestoration.Owner()
    /// The row whose card last took focus. Unlike the restoration owner, it
    /// holds while the menu has focus, so the shell can tell where an Up
    /// that reached the bar came from. The body never reads it.
    @State private var focusedRowSectionId: String?
    /// That row sits below the first of the current rows. Written only when
    /// it flips, so moving between rows doesn't re-evaluate this body.
    @State private var isFocusBelowFirstRow = false
    /// The card the marquee content was last built from, kept so a spoiler
    /// settings change can rebuild it. The settings load after sign-in and
    /// can land after Home has already seeded the marquee.
    @State private var marqueeSource: TVSkylineMarqueeSource?
    /// When focus entered the first card. Nil once it has gone anywhere else.
    @State private var enteredAt: Date?
    @State private var heldRow: TVHeldRow?

    init(
        sections: [ResolvedSection],
        tvRails: [LiveTVHomeRail] = [],
        onOpenTV: @escaping (LiveTVHomeDestination) -> Void = { _ in },
        libraryId: Int? = nil,
        focusRequest: Int = 0,
        detailReturnFocusRequest: Int = 0,
        isTopMenuFocused: Bool = false,
        onTopMenuFocusRequest: (() -> Void)?,
        onItemTap: @escaping (SectionItem, Int?) -> Void,
        onExploreAll: ((ResolvedSection) -> Void)? = nil,
        onRemoveFromContinueWatching: ((SectionItem) -> Void)? = nil,
        onSetWatched: ((SectionItem, Bool) async -> Bool)? = nil
    ) {
        self.sections = sections
        self.tvRails = tvRails
        self.slots = HomeFeedSlot.layout(sections, with: tvRails)
        self.onOpenTV = onOpenTV
        self.focusRequest = focusRequest
        self.detailReturnFocusRequest = detailReturnFocusRequest
        self.isTopMenuFocused = isTopMenuFocused
        self.onTopMenuFocusRequest = onTopMenuFocusRequest
        self.onItemTap = onItemTap
        self.onExploreAll = onExploreAll
        self.onRemoveFromContinueWatching = onRemoveFromContinueWatching
        self.onSetWatched = onSetWatched
        _marqueeModel = State(initialValue: TVFocusMarqueeModel(libraryId: libraryId))
    }

    var body: some View {
        ZStack(alignment: .top) {
            TVSkylineBackdrop(model: marqueeModel)

            // Native scrolling lives only in the bottom row band. The viewport
            // clips at its top edge so rows do not paint through the marquee
            // title, description, and metadata while they scroll upward.
            scrollingRows
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(edges: .bottom)

            // Floats over the band above the row; never focusable or hit-testable.
            TVSkylineMarquee(model: marqueeModel)
            .offset(y: SiloTheme.Skyline.landingContentVerticalOffset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.browseLibraryId, marqueeModel.libraryId)
        .modifier(TVSkylineRowPosition(isBelowFirstRow: $isFocusBelowFirstRow))
        .onAppear {
            marqueeModel.resume()
            seedMarqueeFromFirstItem()
            requestEntryFocus(focusRequest)
        }
        .onDisappear { marqueeModel.suspend() }
        .onChange(of: focusRequest) { _, request in requestEntryFocus(request) }
        .onChange(of: isTopMenuFocused) { _, isFocused in
            if isFocused {
                restorationOwner.sectionId = nil
                enteredAt = nil
            }
        }
        // Rows mount only after the async section load; a deferred entry
        // token re-fires once they exist.
        .onChange(of: slots.map(\.id)) { oldIds, newIds in
            handOffFocusRestoration(from: oldIds, to: newIds)
            keepFocusedRow(from: oldIds, to: newIds)
            updateFocusBelowFirstRow()
            seedMarqueeFromFirstItem()
            if let pending = pendingFocusRequest { requestEntryFocus(pending) }
        }
        .onChange(of: sections.map(\.items)) { _, _ in refreshMarqueeSource() }
        .onChange(of: tvRails) { _, _ in refreshMarqueeSource() }
        .onChange(of: sections.map(\.collections)) { _, _ in refreshMarqueeSource() }
        // A refresh can change only a row's library; the marquee warms in it.
        .onChange(of: sections.map(\.libraryId)) { _, _ in refreshMarqueeSource() }
        // A collection preview names another profile's collection from the
        // profile list, which can arrive after the first preview is built.
        .task(id: sections.flatMap(\.collections).compactMap(\.creatorProfileId)) {
            let cards = sections.flatMap(\.collections)
            guard CollectionOwnerName.needsProfiles(cards),
                  await CollectionOwnerName.profiles() != nil,
                  case .collection = marqueeSource else { return }
            refreshMarqueeSource()
        }
        .onChange(of: EpisodeSpoilerPreferences.shared.settings) { _, _ in
            guard let source = marqueeSource else { return }
            marqueeModel.replaceContent(marqueeContent(for: source))
        }
    }

    // MARK: - Rows

    /// Native vertical row scrolling, clipped to the lower band so rows always
    /// appear from the same bottom area and disappear before the marquee text.
    @ViewBuilder
    private var scrollingRows: some View {
        GeometryReader { proxy in
            let bandHeight = proxy.size.height * SiloTheme.Skyline.rowBandHeightFraction
            // Position the focusable viewport with layout, not a render
            // offset. Its bottom must match the screen's bottom: otherwise
            // tvOS can resolve directional clicks against offscreen space
            // while a swipe still pans far enough to reveal the next target.
            let bandTop = min(
                proxy.size.height,
                max(0, proxy.size.height - bandHeight + SiloTheme.Skyline.landingContentVerticalOffset)
            )
            let visibleBandHeight = max(0, proxy.size.height - bandTop)
            let trailingPreviewPadding = max(
                0,
                visibleBandHeight - SiloTheme.Skyline.rowBandBottomInset
            )

            ScrollView(.vertical, showsIndicators: false) {
                // Bound the live view graph to nearby rows. Keeping the
                // entire feed mounted makes focus and scroll transactions
                // traverse offscreen card, image, and button subgraphs.
                // The native scroll container loads directional targets;
                // its viewport uses the corrected layout frames above.
                LazyVStack(alignment: .leading, spacing: SiloTheme.Skyline.rowBandPreviewSpacing) {
                    ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                        feedRow(slot, index: index)
                            .fixedSize(horizontal: false, vertical: true)
                            .id(slot.id)
                    }
                }
                .scrollTargetLayout()
                // Allows the final row to top-align like every prior row,
                // with a blank preview area underneath instead of clamping.
                .padding(.bottom, trailingPreviewPadding)
            }
            .scrollTargetBehavior(.viewAligned)
            // Row changes animate the band; the marquee holds its backdrop
            // swap until the scroll settles so the two never composite in
            // the same frames.
            .onScrollPhaseChange { _, phase in
                marqueeModel.setBackdropDeferred(phase != .idle)
            }
            .modifier(TVMenuEntryScroll(
                request: lastAppliedRequest, isTopMenuFocused: isTopMenuFocused, holdsRows: true, heldRow: heldRow,
                onReady: claimEntryFocus
            ))
            .frame(width: proxy.size.width, height: visibleBandHeight, alignment: .topLeading)
            .clipped()
            .padding(.top, bandTop)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private func feedRow(_ slot: HomeFeedSlot, index: Int) -> some View {
        switch slot {
        case .section(let section):
            featuredRow(section, index: index)
        case .tv(let rail):
            LiveTVHomeRowView(
                rail: rail, open: onOpenTV, isFirst: index == 0, isTopMenuFocused: isTopMenuFocused,
                focusRequest: entryToken(for: rail.id),
                mayClaimFocus: { !isTopMenuFocused && restorationOwner.sectionId == rail.id },
                onMoveUp: onTopMenuFocusRequest,
                onFocus: { item in
                    noteCardFocus(item?.id, in: rail.id)
                    restorationOwner.sectionId = rail.id
                    guard let item else { return }
                    let source = TVSkylineMarqueeSource.channel(item, rail: rail)
                    marqueeSource = source
                    marqueeModel.preview(marqueeContent(for: source), neighborBackdropURLs: [])
                }
            )
        }
    }

    @ViewBuilder
    private func featuredRow(_ section: ResolvedSection, index: Int) -> some View {
        let isFirstRow = index == 0
        let rowLibraryId = libraryId(of: section)
        SectionRow(
            section: section,
            onItemTap: { item in onItemTap(item, rowLibraryId) },
            onExploreAll: onExploreAll.map { open in { open(section) } },
            onRemoveFromContinueWatching: onRemoveFromContinueWatching,
            onSetWatched: onSetWatched,
            // Cold entry: let the engine's *initial* focus resolution land on
            // the first card so it renders already focused instead of growing
            // a few frames after the page paints. `.automatic` keeps d-pad
            // movement between rows geometric — only system-initiated
            // resolutions use the preference. While the top menu owns focus
            // the priority is raised to `.userInitiated`: a Down press from
            // the bar is resolved natively by the engine (the bar's
            // `onMoveCommand` only fires when no native move exists), and
            // without the preference it lands on whichever card sits under
            // the centered tab instead of the left-most one. The imperative
            // entry token below is unchanged and covers every other entry path.
            prefersDefaultFocusOnFirstItem: isFirstRow,
            defaultFocusPriority: isTopMenuFocused ? .userInitiated : .automatic,
            focusRequest: entryToken(for: section.id),
            detailReturnFocusRequest: detailReturnFocusRequest,
            // This is the sole directional interception: Up from the first
            // content row crosses the intentional page-to-tab-bar boundary.
            // Every other vertical move remains native.
            onMoveUp: isFirstRow ? onTopMenuFocusRequest : nil,
            onItemFocus: { item in
                noteCardFocus(item.contentId, in: section.id)
                restorationOwner.sectionId = section.id
                previewFocusedItem(item, in: section)
            },
            // The marquee keeps the last card it previewed.
            onExploreAllFocus: {
                noteCardFocus(nil, in: section.id)
                restorationOwner.sectionId = section.id
            },
            onCollectionFocus: { card in
                noteCardFocus(card.rowKey, in: section.id)
                restorationOwner.sectionId = section.id
                previewFocusedCollection(card, in: section)
            },
            cardWidth: SiloTheme.Skyline.denseCardWidth(for: SectionRow.layout(for: section)),
            cardVerticalPadding: SiloTheme.Skyline.rowBandCardVerticalPadding,
            focusRestorationOwner: TVRowRestoration(owner: restorationOwner, sectionId: section.id)
        )
        .transformEnvironment(\.watchPartyCardRemoval) { action in
            if section.sectionType != "watch_party_together", !section.isContinueWatchingSection { action = nil }
        }
        .modifier(TVSkylineArtworkVisibility(onVisible: {
            warmRows(after: tvRails.isEmpty ? index : sections.firstIndex { $0.id == section.id } ?? index)
        }))
        // Play and the card menus open in the row's library too.
        .environment(\.browseLibraryId, rowLibraryId)
    }

    /// The library a row's cards open in: the page's, else the one library
    /// the row names, as on web.
    private func libraryId(of section: ResolvedSection) -> Int? {
        marqueeModel.libraryId ?? section.libraryId
    }

    /// Decode the leading cards of the row below one that came into view,
    /// so a Down press reveals painted artwork rather than thumbhashes, and
    /// draw their badges so mounting the row takes less of a frame. The row
    /// under the focused one is partly in view, so two are always ready. More
    /// would push out what is on screen above them.
    private func warmRows(after index: Int) -> [CardArtwork] {
        let next = sections.dropFirst(index + 1).prefix(1)
        let titles = ArtworkLookahead.warmRows(next, items: { section in
            Array(section.items.prefix(ArtworkLookahead.cardsAhead(in: SectionRow.layout(for: section))))
        }) { section, item in
            let layout = SectionRow.layout(for: section)
            return MediaRow.cardArtwork(
                for: item,
                layout: layout,
                cardWidth: SiloTheme.Skyline.denseCardWidth(for: layout)
            )
        }
        let collections = ArtworkLookahead.warmRows(next, items: \.collections) { _, card in
            TVCollectionsRow.cardArtwork(for: card, cardWidth: SiloTheme.Skyline.denseCardWidth(for: .poster))
        }
        for section in next {
            let layout = SectionRow.layout(for: section)
            TVCardBadges.shared.prepare(
                section.items.prefix(ArtworkLookahead.cardsAhead),
                layout: layout,
                size: MediaRow.artworkSize(layout: layout, cardWidth: SiloTheme.Skyline.denseCardWidth(for: layout)),
                scale: displayScale,
                locale: locale
            )
        }
        return titles + collections
    }

    // MARK: - Focus

    /// Entry focus → the first row's first card. Tokens that arrive before
    /// the rows mount wait as a pending claim. A claim is dropped while the
    /// menu holds focus, so neither a late fetch (library loads async, so its
    /// feed mounts after entry) nor a stale token ever yanks focus away from
    /// the user once they've moved up into the bar. On a normal tab entry the
    /// shell has already relinquished the menu, so the claim proceeds. The
    /// request token is monotonic, so re-entry always lands fresh while
    /// onAppear/onChange can't double-claim the same value.
    private func requestEntryFocus(_ request: Int) {
        guard request > 0 else { return }
        guard !slots.isEmpty else {
            pendingFocusRequest = request
            return
        }
        pendingFocusRequest = nil
        if isTopMenuFocused { return }
        guard request != lastAppliedRequest else { return }
        lastAppliedRequest = request
    }

    /// `card` is nil for a row's trailing Explore all card.
    private func noteCardFocus(_ card: String?, in sectionId: String) {
        if card == nil || sectionId != slots.first?.id || card != slots.first?.firstCardID {
            enteredAt = nil
        } else if focusedRowSectionId == nil {
            enteredAt = .now
        }
        if focusedRowSectionId != sectionId { focusedRowSectionId = sectionId }
        updateFocusBelowFirstRow()
    }

    /// Read against the current rows, so a refresh that removes the rows above
    /// the focused one doesn't leave it marked as below the first.
    private func updateFocusBelowFirstRow() {
        let index = focusedRowSectionId.flatMap { id in slots.firstIndex { $0.id == id } }
        let isBelow = (index ?? 0) > 0
        if isFocusBelowFirstRow != isBelow { isFocusBelowFirstRow = isBelow }
    }

    private func entryToken(for row: String) -> Int { row == entryRow ? contentFocusToken : 0 }

    private func claimEntryFocus(_ request: Int) {
        guard !isTopMenuFocused,
              lastAppliedRequest == request,
              let firstSectionId = slots.first?.id else { return }
        restorationOwner.sectionId = firstSectionId
        focusedRowSectionId = firstSectionId
        updateFocusBelowFirstRow()
        enteredAt = .now
        entryRow = firstSectionId
        contentFocusToken += 1
    }

    /// Home's Live TV rows load by themselves, and one can come in above the
    /// row with focus. Everything below it moves down then, but focus does not
    /// and nothing scrolls. A page that has only just opened starts over on its
    /// new first card. Anywhere else the viewer stays where they are.
    private func keepFocusedRow(from oldIds: [String], to newIds: [String]) {
        switch TVFeedRowChange(
            from: oldIds, to: newIds, focused: focusedRowSectionId, menuHasFocus: isTopMenuFocused,
            hasJustEntered: enteredAt.map { Date.now.timeIntervalSince($0) < TVFeedRowChange.entryLimit } == true
        ) {
        case .none: break
        case .showTop:
            // The next change is measured from the row that is on top now.
            focusedRowSectionId = newIds.first
            heldRow = TVHeldRow(id: nil)
        case .enterAgain:
            let top = TVHeldRow(id: nil)
            heldRow = top
            claimEntryFocus(lastAppliedRequest)
            // tvOS 27 can still scroll one row down after focus has landed.
            // A change that came in since then has its own place to hold.
            let first = newIds.first
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard heldRow == top, focusedRowSectionId == first else { return }
                heldRow = TVHeldRow(id: nil)
            }
        case .hold(let row): heldRow = TVHeldRow(id: row)
        }
    }

    /// Not interested on a title page can empty the row it was opened from,
    /// and Home then drops that row. Hand restoration to the row that took its
    /// place (or the one above, when it was last), so Back still lands on a card.
    private func handOffFocusRestoration(from oldIds: [String], to newIds: [String]) {
        guard let ownerId = restorationOwner.sectionId,
              !newIds.contains(ownerId),
              let ownerIndex = oldIds.firstIndex(of: ownerId),
              !newIds.isEmpty else { return }
        restorationOwner.sectionId = newIds[min(ownerIndex, newIds.count - 1)]
    }

    private func previewFocusedItem(_ item: SectionItem, in section: ResolvedSection) {
        marqueeSource = .title(item, section: section)
        marqueeModel.preview(
            marqueeContent(for: item, in: section),
            neighborBackdropURLs: neighborBackdropURLs(around: item, in: section)
        )
    }

    private func previewFocusedCollection(_ card: SectionCollectionCard, in section: ResolvedSection) {
        marqueeSource = .collection(card, section: section)
        marqueeModel.preview(
            marqueeContent(for: card, in: section),
            neighborBackdropURLs: neighborBackdropURLs(around: card, in: section)
        )
    }

    private func marqueeContent(for source: TVSkylineMarqueeSource) -> TVMarqueeContent {
        switch source {
        case .title(let item, let section): marqueeContent(for: item, in: section)
        case .collection(let card, let section): marqueeContent(for: card, in: section)
        case .channel(let item, let rail): marqueeContent(for: LiveTVOnNowCard(item), in: rail)
        }
    }

    /// A station has no library item to enrich or write watch state against.
    private func marqueeContent(for card: LiveTVOnNowCard, in rail: LiveTVHomeRail) -> TVMarqueeContent {
        let format = LiveTVFormat(zone: rail.timeZone, locale: locale)
        let meta = [card.channel.displayName, format.secondLine(card)].compactMap { $0 }
        return TVMarqueeContent(
            id: "\(rail.id)#\(card.id)", contentId: nil, rowId: rail.id,
            eyebrow: rail.title(locale: locale), title: card.heading ?? card.channel.displayName,
            logoUrl: nil, badges: [], metaParts: meta, rating: nil, trailingMetaParts: [],
            runtimeMetaIndex: meta.count, runtimeText: nil, synopsis: card.overview,
            backdropUrl: card.backdropUrl, backdropThumbhash: card.backdropThumbhash,
            fallbackArtworkUrl: card.posterUrl, fallbackArtworkThumbhash: card.posterThumbhash,
            fallbackArtworkAspect: .poster, baseOverlayData: nil, contentRatingBadge: card.rating,
            progressUpdatedAt: nil, prefersLastUsedPlaybackMetadata: false,
            isEpisode: false, protectsEpisodeImages: false, seriesContextId: nil,
            seriesContextSeasonNumber: nil
        )
    }

    private func marqueeContent(for item: SectionItem, in section: ResolvedSection) -> TVMarqueeContent {
        var content = TVMarqueeContent(
            item: item,
            rowId: section.id,
            rowTitle: section.displayTitle(in: locale),
            isContinueWatching: section.isContinueWatchingSection,
            isFeatured: section.isFeatured,
            spoilers: EpisodeSpoilerPreferences.shared.settings
        )
        content.libraryId = libraryId(of: section)
        return content
    }

    /// A collection preview, built like the Requests page's previews: no
    /// content id, so the marquee requests no title detail. A server
    /// collection's backdrop fills the hero as a title's does; without one
    /// the poster is framed as a cover there, and a collection with neither
    /// shows only the text.
    private func marqueeContent(for card: SectionCollectionCard, in section: ResolvedSection) -> TVMarqueeContent {
        var meta: [String] = []
        if card.itemCount > 0 {
            meta.append(AppLanguage.string(
                .collectionsItemCount(count: card.itemCount, LocaleFormat.groupedCount(card.itemCount, locale: locale)),
                locale: locale
            ))
        }
        if let byline = CollectionOwnerName.byline(for: card, locale: locale) {
            meta.append(byline)
        }
        return TVMarqueeContent(
            id: "\(section.id)#\(card.rowKey)",
            contentId: nil,
            rowId: section.id,
            eyebrow: section.displayTitle(in: locale),
            title: card.title,
            logoUrl: nil,
            badges: [],
            metaParts: meta,
            rating: nil,
            trailingMetaParts: [],
            runtimeMetaIndex: meta.count,
            runtimeText: nil,
            synopsis: nil,
            backdropUrl: card.backdropUrl,
            backdropThumbhash: card.backdropThumbhash,
            fallbackArtworkUrl: card.posterUrl,
            fallbackArtworkThumbhash: card.posterThumbhash,
            fallbackArtworkAspect: .poster,
            baseOverlayData: nil,
            contentRatingBadge: nil,
            progressUpdatedAt: nil,
            prefersLastUsedPlaybackMetadata: false,
            isEpisode: false,
            protectsEpisodeImages: false,
            seriesContextId: nil,
            seriesContextSeasonNumber: nil
        )
    }

    /// Backdrops of the collections on either side of `card` in its row.
    private func neighborBackdropURLs(
        around card: SectionCollectionCard,
        in section: ResolvedSection
    ) -> [String] {
        guard let index = section.collections.firstIndex(where: { $0.rowKey == card.rowKey }) else { return [] }
        let radius = SiloTheme.Skyline.marqueeNeighborBackdropPrefetchRadius
        let window = section.collections.indices.clamped(to: (index - radius)..<(index + radius + 1))
        return window.compactMap { $0 == index ? nil : section.collections[$0].backdropUrl }
    }

    /// Section-level backdrops of the cards on either side of `item` in its
    /// row: a card's own backdrop, or an episode's series backdrop when the
    /// card carries one. Other episodes and items without a backdrop
    /// resolve their hero art from detail enrichment, which is a metadata
    /// request the marquee already rate-limits and must not be duplicated
    /// here for cards the user may never rest on.
    private func neighborBackdropURLs(
        around item: SectionItem,
        in section: ResolvedSection
    ) -> [String] {
        guard let index = section.items.firstIndex(where: { $0.id == item.id }) else { return [] }
        let radius = SiloTheme.Skyline.marqueeNeighborBackdropPrefetchRadius
        let window = section.items.indices.clamped(to: (index - radius)..<(index + radius + 1))
        return window.compactMap { neighborIndex -> String? in
            guard neighborIndex != index else { return nil }
            let neighbor = section.items[neighborIndex]
            if let seriesBackdrop = neighbor.episodeSeriesBackdrop { return seriesBackdrop.url }
            guard neighbor.type.lowercased() != "episode",
                  let url = neighbor.backdropUrl, !url.isEmpty else { return nil }
            return url
        }
    }

    /// Seed the first card as soon as sections exist, so cold entry does not
    /// wait for a focus report or the backdrop rest delay. A later focus
    /// report remains authoritative if the engine lands on another card.
    private func seedMarqueeFromFirstItem() {
        guard marqueeModel.content == nil,
              let source = slots.first.flatMap(TVSkylineMarqueeSource.firstCard(in:)) else { return }
        marqueeSource = source
        marqueeModel.seed(marqueeContent(for: source))
    }

    /// The rows changed: keep the previewed card, rebuilt from the new rows,
    /// while it is still there; otherwise start over from the first card.
    private func refreshMarqueeSource() {
        guard let source = marqueeSource?.refreshed(in: sections, tvRails: tvRails) else {
            marqueeSource = nil
            marqueeModel.clearSelection()
            seedMarqueeFromFirstItem()
            return
        }
        marqueeSource = source
        marqueeModel.replaceContent(marqueeContent(for: source))
    }

}

/// What happens to the row with focus when rows come or go around it.
enum TVFeedRowChange: Equatable {
    case none
    /// The menu has focus, and a row came in above the first one or the first
    /// one went. The page stays at its top. Left alone, the scroll view would
    /// keep the old first row in view and a new one out of it.
    case showTop
    /// Focus goes to the first card.
    case enterAgain
    /// This row stays at the top of the band.
    case hold(String)

    /// How long after focus entered the page a new first row still takes it.
    static let entryLimit: TimeInterval = 2

    init(from old: [String], to new: [String], focused: String?, menuHasFocus: Bool, hasJustEntered: Bool) {
        guard let focused, let before = old.firstIndex(of: focused) else {
            self = .none
            return
        }
        guard let now = new.firstIndex(of: focused) else {
            // The first row is gone, and focus with it. The next one is first.
            self = before > 0 || new.isEmpty ? .none : menuHasFocus ? .showTop : .enterAgain
            return
        }
        if before == now {
            self = .none
        } else if before > 0 {
            self = .hold(focused)
        } else if menuHasFocus {
            self = .showTop
        } else {
            self = hasJustEntered ? .enterAgain : .hold(focused)
        }
    }
}

/// The card the marquee preview was built from: a title or a collection,
/// with its row.
private enum TVSkylineMarqueeSource {
    case title(SectionItem, section: ResolvedSection)
    case collection(SectionCollectionCard, section: ResolvedSection)
    case channel(LiveTVOnNowItem, rail: LiveTVHomeRail)

    /// The first card of `section`, in the kind the row holds.
    static func firstCard(in slot: HomeFeedSlot) -> TVSkylineMarqueeSource? {
        switch slot {
        case .tv(let rail):
            return rail.items.first.map { .channel($0, rail: rail) }
        case .section(let section):
            if section.holdsCollections {
                return section.collections.first.map { .collection($0, section: section) }
            }
            return section.items.first.map { .title($0, section: section) }
        }
    }

    /// The same card in `sections`, or nil when its row no longer shows it.
    func refreshed(in sections: [ResolvedSection], tvRails: [LiveTVHomeRail]) -> TVSkylineMarqueeSource? {
        switch self {
        case .channel(let item, let rail):
            guard let row = tvRails.first(where: { $0.id == rail.id }),
                  let current = row.items.first(where: { $0.id == item.id }) else { return nil }
            return .channel(current, rail: row)
        case .title(let item, let section):
            guard let row = sections.first(where: { $0.id == section.id }),
                  let current = row.items.first(where: { $0.contentId == item.contentId }) else { return nil }
            return .title(current, section: row)
        case .collection(let card, let section):
            guard let row = sections.first(where: { $0.id == section.id }),
                  let current = row.collections.first(where: { $0.rowKey == card.rowKey }) else { return nil }
            return .collection(current, section: row)
        }
    }
}

/// Crossing the first row only changes the shell's Up behavior. Keep the
/// preference read out of the feed so it doesn't rebuild the visible cards.
private struct TVSkylineRowPosition: ViewModifier {
    @Binding var isBelowFirstRow: Bool

    func body(content: Content) -> some View {
        content.preference(key: TVPageFocusBelowFirstRowKey.self, value: isBelowFirstRow)
    }
}

/// Cancel artwork work when a row leaves the viewport without removing its
/// buttons from the native focus graph. Visibility changes only at the edge.
private struct TVSkylineArtworkVisibility: ViewModifier {
    /// Runs each time the row comes into view and returns the artwork it
    /// warmed, which is cancelled when the row leaves the viewport.
    let onVisible: () -> [CardArtwork]
    @State private var isVisible = false
    @State private var warmed: [CardArtwork] = []

    func body(content: Content) -> some View {
        if AppleDecodeCapabilities.isAppleTVHD {
            // The lazy stack mounts nearby rows and LazyImage cancels at
            // disappearance. Toggling the environment as each row crosses
            // the viewport rebuilds all its images during the scroll.
            content
        } else {
            content
                .environment(\.tvArtworkLoadingEnabled, isVisible)
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    isVisible = visible
                    if visible {
                        warmed = onVisible()
                    } else {
                        // Cards already on screen keep their own requests.
                        PosterImageCache.stopPrefetchingArtwork(warmed)
                        warmed = []
                    }
                }
        }
    }
}

/// Observe preview changes at the leaves. Reading the model's properties in
/// the feed's body makes every artwork, tint, and enrichment update rebuild
/// the scrolling rows and their focusable cards as well. Also used by the
/// Requests page.
struct TVSkylineBackdrop: View {
    let model: TVFocusMarqueeModel

    var body: some View {
        TVRootHeroBackdrop(
            tints: model.tints,
            artworkURL: model.backdropURL,
            artworkThumbhash: model.backdropThumbhash,
            artworkCoverAspect: model.backdropCoverAspect,
            isVisible: model.backdropURL != nil,
            crossfadeDuration: SiloTheme.Skyline.marqueeCrossfadeDuration,
            washCrossfadeDuration: SiloTheme.Skyline.marqueeWashCrossfadeDuration
        )
    }
}

struct TVSkylineMarquee: View {
    let model: TVFocusMarqueeModel

    /// How long a card must hold focus before its description is translated
    /// on view, so rolling across a row starts no jobs.
    private static let translationDwell: Duration = .milliseconds(1500)

    var body: some View {
        TVFocusMarquee(
            content: displayedContent,
            enrichment: model.enrichment
        )
        .task(id: translationRequest) {
            // Featured cards in `auto` mode only. The marquee has no
            // focusable controls, so `button` mode leaves the action to the
            // detail page's More menu.
            guard let trigger = translationRequest else { return }
            try? await Task.sleep(for: Self.translationDwell)
            guard !Task.isCancelled else { return }
            CardDescriptionTranslation.shared.cardDidAppear(
                contentId: trigger.contentId,
                pendingLanguage: trigger.language,
                libraryId: model.content?.libraryId
            )
        }
    }

    /// The focused card with any landed translation and its status.
    private var displayedContent: TVMarqueeContent? {
        guard var content = model.content else { return nil }
        guard !content.hidesSynopsis else { return content }
        let presentation = translationPresentation(for: content)
        content.synopsis = presentation.overview
        content.translationStatus = presentation.status
        return content
    }

    private var translationRequest: TVMarqueeTranslationRequest? {
        guard let content = model.content else { return nil }
        return content.onViewTranslationRequest(
            pendingLanguage: translationPresentation(for: content).pendingLanguage,
            mode: AICapabilities.shared.metadataOnView
        )
    }

    private func translationPresentation(for content: TVMarqueeContent) -> CardDescriptionTranslation.Presentation {
        CardDescriptionTranslation.shared.presentation(
            contentId: content.contentId,
            overview: content.synopsis,
            pendingLanguage: content.pendingTranslationLanguage,
            machineTranslatedFields: content.machineTranslatedFields
        )
    }
}

#endif
