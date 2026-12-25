import SwiftUI
#if os(tvOS)
import os
#endif

/// Layout mode for a horizontal media row.
/// Poster rows use tall (2:3) poster cards; thumbnail rows use wide 16:9
/// episode stills — pick thumbnail for episode-centric sections like
/// "Next Up" and resume rows like Continue Watching. Square
/// rows use 1:1 tiles for audiobook covers.
enum MediaRowLayout {
    case poster
    case thumbnail
    case square
}

/// Keep ownership in the feed, but read it only in the restoration
/// observer and callbacks. Constructing a computed Binding reads its initial
/// value while SwiftUI builds each row, so every Up/Down invalidates them all.
struct TVRowRestoration {
    @Observable final class Owner {
        var sectionId: String?
    }

    let owner: Owner
    let sectionId: String
    var isOwner: Bool { owner.sectionId == sectionId }

    func claim() { owner.sectionId = sectionId }
}

/// A horizontal scrolling row of media cards with a title header (optional
/// icon) and safe-area leading padding.
struct MediaRow: View {
    @Environment(\.locale) private var locale
    #if !os(tvOS)
    @Environment(AppRouter.self) private var router
    @Environment(\.browseLibraryId) private var browseLibraryId
    #endif
    let title: String
    let items: [SectionItem]
    let onItemTap: (String) -> Void
    /// tvOS-only direct-play action for focused leaf items. Container items
    /// intentionally receive no Play/Pause command and retain normal focus.
    var onItemPlay: ((SectionItem) -> Void)? = nil
    /// Opens the row's full page: a trailing Explore all card on every
    /// platform, and the title on touch platforms.
    var onExploreAll: (() -> Void)? = nil
    var showProgress: Bool = false
    var icon: String? = nil
    var layout: MediaRowLayout = .poster
    /// Preserve a caller's immediate thumbnail action instead of presenting
    /// item detail. Used by Player "On Deck"; normal media rows leave this off.
    var usesProvidedThumbnailTapAction: Bool = false
    /// When true (and there are items), the row's first card becomes the
    /// default focus target — on initial appearance AND on user-driven
    /// d-pad entry into the row's focus section. Implemented via
    /// `.defaultFocus($focusedItemId, firstId, priority: .userInitiated)`;
    /// see docs/tvos-focus.md (default focus with `.userInitiated`).
    var prefersDefaultFocusOnFirstItem: Bool = false
    /// Priority for the first-item default focus. `.userInitiated` (the
    /// default) also snaps d-pad entry into the row onto the first card;
    /// pass `.automatic` when only the engine's own resolutions (initial
    /// focus on cold launch) should use the preference, keeping directional
    /// entry geometric.
    var defaultFocusPriority: DefaultFocusEvaluationPriority = .userInitiated
    /// tvOS-only: once focus leaves the row, scroll the strip back to its
    /// first card. Pair with `prefersDefaultFocusOnFirstItem` so d-pad
    /// re-entry finds that card loaded; a strip left deep in a LazyHStack
    /// unloads it and entry falls back to the nearest visible card.
    var scrollsToFirstItemWhenFocusLeaves: Bool = false
    /// Programmatic kick: when this value changes to non-zero, focus
    /// jumps to the first item. Used by callers (e.g. Home's SectionRow) that
    /// shift focus from an unrelated view rather than via d-pad entry —
    /// where `.userInitiated` defaultFocus alone doesn't fire because the
    /// focus engine isn't doing the moving.
    var focusRequest: Int = 0
    /// Optional item to claim for a programmatic row handoff. When absent the
    /// request retains its existing first-item behavior. Skyline uses this to
    /// restore the exact card last focused in the preceding row.
    var focusRequestItemId: String? = nil
    /// Monotonic token emitted when a card-pushed detail route pops. The row
    /// that still owns restoration reclaims its exact last-focused card.
    var detailReturnFocusRequest: Int = 0
    var onRemoveFromContinueWatching: ((SectionItem) -> Void)? = nil
    /// Optional tvOS context-menu route used by Continue Watching. Select can
    /// remain a direct resume action while long press still exposes the parent
    /// Series or Movie detail page.
    var onOpenContextDetail: ((SectionItem) -> Void)? = nil
    /// Continue Watching exposes Resume/Play in the long-press menu while
    /// Select opens detail. Other rows keep Play/Pause as a remote shortcut
    /// only, avoiding a redundant menu entry on ordinary discovery cards.
    var showsPlayInContextMenu = false
    /// tvOS thumbnail cards show the version saved with their progress. Only
    /// Home's Continue Watching row asks for it; see `EpisodeThumbCard`.
    var showsSavedPlaybackMetadata = false
    var onSetWatched: ((SectionItem, Bool) async -> Bool)? = nil
    var onMoveUp: (() -> Void)? = nil
    /// tvOS-only: reports which of the row's items holds card focus —
    /// the Skyline focus marquee mirrors it. Fires on focus gain only;
    /// focus leaving the row (nil) is deliberately not reported so the
    /// marquee retains the last previewed item while focus is in chrome.
    var onItemFocus: ((SectionItem) -> Void)? = nil
    /// tvOS-only: the trailing Explore all card took focus.
    var onExploreAllFocus: (() -> Void)? = nil
    /// Optional width for poster/square cards — Skyline's dense landing
    /// rows (§5.6) pass a compact width. Episode thumbs are unaffected.
    var cardWidth: CGFloat? = nil
    /// Optional unscaled width for episode thumbs; nil keeps
    /// `SiloTheme.thumbnailCardWidth`.
    var thumbnailCardWidth: CGFloat? = nil
    /// Optional tvOS-only vertical padding override for the card strip.
    /// Standard rows keep the default breathing room for focus lift.
    var cardVerticalPadding: CGFloat? = nil
    /// Down at the row's boundary — used by the Skyline section pager to
    /// page to the next section (there is no row geometrically below).
    var onMoveDown: (() -> Void)? = nil
    /// tvOS-only ownership gate for focus restoration after membership
    /// mutations. The host keeps this true while this row owns focus (including
    /// its context-menu flow) and clears it when focus moves to chrome or a
    /// different row.
    var focusRestorationOwner: TVRowRestoration? = nil

    @FocusState private var focusedItemId: String?
    #if os(tvOS)
    @Environment(\.displayScale) private var displayScale
    private let cardInputs = TVFocusInputs()

    /// Each focus token is applied once. Tracked so the claim works on a
    /// freshly-mounted row too (the Skyline section pager swaps the row's
    /// identity per page, so the kick has to land on `onAppear`, not only
    /// on a `focusRequest` change).
    @State private var lastAppliedFocusRequest = 0
    /// Survives the brief nil produced when a context menu dismisses or its
    /// focused card is removed, so a membership refresh can hand focus to a
    /// neighboring card instead of leaving the row without an owner.
    @State private var lastFocusedItemId: String?
    @State private var focusRestorationGeneration = 0
    @State private var lastAppliedDetailReturnFocusRequest = 0
    /// False while a pushed page covers the row (or it is scrolled away).
    @State private var isOnScreen = false
    private static let focusLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "org.siloserver.silo",
        category: "TVFocus"
    )
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: rowVerticalSpacing) {
            header
            scrollContent
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(tvOS)
        .focusSection()
        .modifier(TVRowMoveHandler(onMoveUp: onMoveUp, onMoveDown: onMoveDown))
        .modifier(TVRowFocusObserver(focusedItemId: $focusedItemId) { newValue in
            if newValue == SectionExploreAllCard.focusId {
                lastFocusedItemId = newValue
                onExploreAllFocus?()
                return
            }
            guard let index = items.firstIndex(where: { $0.contentId == newValue }) else { return }
            let item = items[index]
            lastFocusedItemId = newValue
            Self.focusLogger.debug("mediaRow.focus changed")
            onItemFocus?(item)
            warmCards(after: index)
        })
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .modifier(TVRowRestorationObserver(row: focusRestorationOwner) {
            focusRestorationGeneration += 1
        })
        #endif
    }

    #if os(tvOS)
    private func applyFocusRequest(_ request: Int, proxy: ScrollViewProxy) {
        guard request > 0, request != lastAppliedFocusRequest,
              let targetItem = focusRequestItemId.flatMap({ requestedId in
                  items.first(where: { $0.contentId == requestedId })
              }) ?? items.first,
              focusRestorationOwner?.isOwner != false else { return }
        lastAppliedFocusRequest = request
        focusRestorationGeneration += 1
        let generation = focusRestorationGeneration
        // A recycled row can retain this value after UIKit drops its focus.
        // Clear it so reselecting the same entry card produces a fresh claim.
        focusedItemId = nil
        // Scroll to the requested card first, claim a turn later: a row parked
        // deep in its strip can keep that card unmounted (LazyHStack) or clipped, and
        // the focus engine silently drops @FocusState writes to views it
        // can't focus. The instant scroll mounts/unclips the card; the
        // deferred write then lands on a focusable target.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(targetItem.id, anchor: .center)
        }
        DispatchQueue.main.async {
            Self.focusLogger.debug("mediaRow.applyFocus request=\(request, privacy: .public)")
            claimRequestedItemFocus(targetItem, generation: generation)
        }
    }

    /// Wait a turn before scrolling: focus can read nil briefly while it moves
    /// between cards or a context menu dismisses, and scrolling then would
    /// pull the strip out from under the user.
    private func scrollToFirstItemIfUnfocused(proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            guard focusedItemId == nil, let firstItem = items.first else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(firstItem.id, anchor: .leading)
            }
        }
    }

    /// Write the claim, then verify it actually stuck and re-assert if not.
    /// A single write races two things that both win by coming later: the
    /// engine's remembered-focus repair after the top bar resigns, and the
    /// layout that mounts the requested card after scrolling. @FocusState
    /// reflects actual focus, so a write that hasn't landed reads back as a
    /// different value. Restoration ownership cancels retries when focus leaves the row.
    private func claimRequestedItemFocus(
        _ targetItem: SectionItem,
        generation: Int,
        attempt: Int = 0
    ) {
        guard generation == focusRestorationGeneration,
              focusRestorationOwner?.isOwner != false,
              items.contains(where: { $0.contentId == targetItem.contentId }) else { return }
        focusedItemId = targetItem.contentId
        lastFocusedItemId = targetItem.contentId
        onItemFocus?(targetItem)
        // While a card in another row holds focus, tvOS queues this write
        // until focus next changes. Ask for that change now.
        DispatchQueue.main.async {
            if focusedItemId == nil { TVFocusSystemProbe.requestFocusUpdate() }
        }
        // Allow a bounded window for lazy layout and the engine's entry repair.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard focusedItemId != targetItem.contentId else { return }
            guard attempt < 8, generation == focusRestorationGeneration,
                  focusRestorationOwner?.isOwner != false,
                  items.contains(where: { $0.contentId == targetItem.contentId }) else {
                // Withdraw a claim that never landed. Left queued, it takes
                // focus away from wherever the viewer goes next. A value here
                // means they are on another card in this row: leave that alone.
                if focusedItemId == nil { focusedItemId = nil }
                return
            }
            Self.focusLogger.debug("mediaRow.reclaimFocus attempt=\(attempt + 1, privacy: .public)")
            claimRequestedItemFocus(
                targetItem,
                generation: generation,
                attempt: attempt + 1
            )
        }
    }

    /// Continue Watching can reorder after the navigation pop has restored
    /// focus. Reveal the same card at its new index without choosing another
    /// focus target or scrolling a row the viewer has already left.
    private func revealMovedCard(_ id: String, proxy: ScrollViewProxy) {
        let generation = focusRestorationGeneration
        DispatchQueue.main.async {
            guard isOnScreen, focusRestorationOwner?.isOwner == true,
                  generation == focusRestorationGeneration,
                  lastFocusedItemId == id,
                  focusedItemId == id || focusedItemId == nil else { return }
            proxy.scrollTo(id)
        }
    }

    /// Context-menu mutations can remove the focused card from a
    /// membership-driven row (Continue Watching, Next Up, or a recommendation
    /// row after Not interested). Preserve its old
    /// position and claim the card that slid into that slot, falling back to
    /// the preceding card when the removed item was last.
    private func restoreFocusAfterItemRemoval(from oldIds: [String], to newIds: [String]) {
        guard focusRestorationOwner?.isOwner == true,
              let removedId = lastFocusedItemId,
              let removedIndex = oldIds.firstIndex(of: removedId),
              !newIds.contains(removedId),
              !newIds.isEmpty else { return }

        let replacementId = newIds[min(removedIndex, newIds.count - 1)]
        // A page pushed over Home can remove the card it was opened from
        // (Not interested on a title page). Claiming focus in the covered row
        // would pull focus off that page, so only move the remembered card;
        // the detail-return restore lands on it when the page pops.
        guard isOnScreen else {
            Self.focusLogger.debug("mediaRow.removal while covered: remembered replacement")
            // Cancel any claim still retrying from before the page opened.
            focusRestorationGeneration += 1
            lastFocusedItemId = replacementId
            return
        }
        focusRestorationGeneration += 1
        let generation = focusRestorationGeneration
        Self.focusLogger.debug("mediaRow.restoreFocus after removal")
        claimReplacementFocus(
            replacementId,
            removedId: removedId,
            engineFallbackId: newIds.first,
            generation: generation
        )
    }

    /// Defer until the refreshed LazyHStack has mounted the replacement, then
    /// verify on a later turn after the focus engine has processed the write.
    /// A bounded retry covers the context-menu dismissal repair without
    /// fighting a legitimate focus move to another card.
    ///
    /// When the removal lands after the context menu has closed (any real
    /// network round trip), focus is still on the removed card and tvOS moves
    /// it to the row's first card itself, which scrolls the row back to its
    /// start. Take focus back from that card during the first two attempts,
    /// before a person could have pressed anything.
    private func claimReplacementFocus(
        _ replacementId: String,
        removedId: String,
        engineFallbackId: String?,
        generation: Int,
        attempt: Int = 0
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.08)) {
            let movedByEngine = attempt < 2 && focusedItemId == engineFallbackId
            guard generation == focusRestorationGeneration,
                  focusRestorationOwner?.isOwner == true,
                  focusedItemId == nil || focusedItemId == removedId || movedByEngine else { return }

            focusedItemId = replacementId
            lastFocusedItemId = replacementId

            guard attempt < 8 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard generation == focusRestorationGeneration,
                      focusRestorationOwner?.isOwner == true,
                      focusedItemId != replacementId else { return }
                Self.focusLogger.debug(
                    "mediaRow.reclaimReplacementFocus attempt=\(attempt + 1, privacy: .public)"
                )
                claimReplacementFocus(
                    replacementId,
                    removedId: removedId,
                    engineFallbackId: engineFallbackId,
                    generation: generation,
                    attempt: attempt + 1
                )
            }
        }
    }

    /// A NavigationStack pop can remount Home with no focus owner at all,
    /// which also leaves Up unable to reach the top menu. The Skyline host
    /// retains the launch row as the sole restoration owner; scroll its exact
    /// last card into the lazy strip, then reclaim it after the pop transaction.
    /// A row handed ownership because the launch row left Home may never have
    /// held focus, or remember a card it no longer shows, so it lands on its
    /// first card.
    private func restoreFocusAfterDetailReturn(
        _ request: Int,
        proxy: ScrollViewProxy
    ) {
        let remembered = lastFocusedItemId.flatMap { isFocusTarget($0) ? $0 : nil }
        guard request > 0,
              request != lastAppliedDetailReturnFocusRequest,
              focusRestorationOwner?.isOwner == true,
              let targetId = remembered ?? items.first?.contentId else { return }

        lastFocusedItemId = targetId
        lastAppliedDetailReturnFocusRequest = request
        focusRestorationGeneration += 1
        let generation = focusRestorationGeneration

        proxy.scrollTo(targetId, anchor: .center)
        DispatchQueue.main.async {
            claimDetailReturnFocus(
                targetId,
                generation: generation
            )
        }
    }

    /// A card this row still shows: one of its items, or its Explore all card.
    private func isFocusTarget(_ id: String) -> Bool {
        if id == SectionExploreAllCard.focusId { return onExploreAll != nil }
        return items.contains(where: { $0.contentId == id })
    }

    /// Reassert only while the same row and same card still own restoration.
    /// If the user moves after focus lands, `lastFocusedItemId` changes and the
    /// bounded retry immediately yields instead of fighting their navigation.
    private func claimDetailReturnFocus(
        _ targetId: String,
        generation: Int,
        attempt: Int = 0
    ) {
        guard generation == focusRestorationGeneration,
              focusRestorationOwner?.isOwner == true,
              lastFocusedItemId == targetId,
              isFocusTarget(targetId) else { return }

        focusedItemId = targetId
        if let targetItem = items.first(where: { $0.contentId == targetId }) {
            onItemFocus?(targetItem)
        }

        // The engine restores the launching card itself when it is still
        // here. When it was removed while covered (Not interested on its
        // page), the engine finds nothing and drops writes until the pop
        // transition ends, so keep claiming for about as long as that runs.
        guard attempt < 10 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard generation == focusRestorationGeneration,
                  focusRestorationOwner?.isOwner == true,
                  lastFocusedItemId == targetId,
                  focusedItemId != targetId else { return }
            Self.focusLogger.debug(
                "mediaRow.reclaimDetailReturnFocus attempt=\(attempt + 1, privacy: .public)"
            )
            claimDetailReturnFocus(
                targetId,
                generation: generation,
                attempt: attempt + 1
            )
        }
    }
    #endif

    // MARK: - Header

    private var header: some View {
        HStack(spacing: headerIconSpacing) {
            #if os(tvOS)
            // A focusable title would add a stop above every row; the
            // trailing card is the row's only way to its page.
            headerTitle
            #else
            if let onExploreAll {
                Button(action: onExploreAll) {
                    HStack(spacing: headerIconSpacing) {
                        headerTitle
                        Image(systemName: "chevron.forward")
                            .font(.system(size: headerIconSize * 0.8, weight: .semibold))
                            .foregroundColor(.siloOnSurface.opacity(0.6))
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(SectionExploreAllCard.label))
            } else {
                headerTitle
            }
            #endif

            Spacer()
        }
        .padding(.horizontal, SiloTheme.safePadding)
    }

    @ViewBuilder
    private var headerTitle: some View {
        if let icon {
            Image(systemName: icon)
                .font(.system(size: headerIconSize, weight: .semibold))
                .foregroundColor(.siloOnSurface)
        }

        // Server headings can be long ("Because You Watched {title}"); a
        // second line would push the cards down out of the row band.
        Text(title)
            .font(.siloHeadline)
            .foregroundColor(.siloOnSurface)
            .lineLimit(1)
    }

    // MARK: - Content

    private var scrollContent: some View {
        ScrollViewReader { rowProxy in
            scrollStrip(rowProxy)
        }
    }

    private func scrollStrip(_ rowProxy: ScrollViewProxy) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: HorizontalMediaRailLayout.cardAlignment, spacing: cardSpacing) {
                ForEach(items) { item in
                    #if os(tvOS)
                    TVFocusContent(
                        inputs: cardInputs,
                        context: locale,
                        isFocused: focusedItemId == item.contentId
                    ) {
                        mediaCard(for: item)
                    }
                    .equatable()
                    #else
                    mediaCard(for: item)
                        .onAppear {
                            if let index = items.firstIndex(where: { $0.id == item.id }) {
                                warmCards(after: index)
                            }
                            // The card opens its own page in this library.
                            DetailPrewarmer.shared.offer(
                                .rowCard(item, libraryId: browseLibraryId), router: router
                            )
                        }
                        .onDisappear {
                            DetailPrewarmer.shared.withdraw(.rowCard(item, libraryId: browseLibraryId))
                        }
                    #endif
                }
                if let onExploreAll, !items.isEmpty {
                    SectionExploreAllCard(
                        size: artworkSize,
                        rowTitle: title,
                        focusedItemId: rowFocusBinding,
                        action: onExploreAll
                    )
                    .id(SectionExploreAllCard.focusId)
                }
            }
            #if !os(tvOS)
            .scrollTargetLayout()
            #endif
            .padding(.vertical, verticalCardPadding)
            .phoneMediaRailBounds(includePad: true)
            .mouseDragScrolling()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        // A content margin, not padding, so settled cards keep the gutter.
        .contentMargins(.horizontal, SiloTheme.safePadding, for: .scrollContent)
        .scrollClipDisabled()
        .mediaRailScrolling()
        #elseif !os(tvOS)
        // A content margin, not padding, so settled cards keep the gutter.
        .contentMargins(.horizontal, SiloTheme.safePadding, for: .scrollContent)
        .mediaRailScrolling()
        #endif
        #if os(tvOS)
        // Keep the gutter outside the scroll view. With content margins,
        // tvOS adds the gutter to the resting offset again when focus leaves
        // the row, shifting every card sideways. An inset viewport gives
        // native focus scrolling and programmatic entry the same origin.
        .padding(.horizontal, SiloTheme.safePadding)
        // tvOS focus lift expands cards on focus — give them breathing room
        // so they don't clip against the row above/below.
        .scrollClipDisabled()
        .applyDefaultFirstItemFocus(
            enabled: prefersDefaultFocusOnFirstItem,
            binding: $focusedItemId,
            firstItemId: items.first?.contentId,
            priority: defaultFocusPriority
        )
        // The programmatic focus kick needs the scroll proxy (it scrolls the
        // strip home before claiming), so it hangs off the strip rather than
        // the row's outer stack.
        .onAppear { applyFocusRequest(focusRequest, proxy: rowProxy) }
        .onChange(of: focusRequest) { _, request in applyFocusRequest(request, proxy: rowProxy) }
        .onAppear {
            restoreFocusAfterDetailReturn(detailReturnFocusRequest, proxy: rowProxy)
        }
        .onChange(of: detailReturnFocusRequest) { _, request in
            restoreFocusAfterDetailReturn(request, proxy: rowProxy)
        }
        .onChange(of: items.map(\.contentId)) { oldIds, newIds in
            if let id = lastFocusedItemId,
               let before = oldIds.firstIndex(of: id),
               let after = newIds.firstIndex(of: id), before != after {
                revealMovedCard(id, proxy: rowProxy)
            } else {
                restoreFocusAfterItemRemoval(from: oldIds, to: newIds)
            }
        }
        // Only the player's Next Up strip needs to observe focus loss.
        .onChange(of: scrollsToFirstItemWhenFocusLeaves && focusedItemId != nil) { _, hasFocus in
            guard !hasFocus else { return }
            scrollToFirstItemIfUnfocused(proxy: rowProxy)
        }
        #endif
    }

    /// Decode the cards past `index` before they scroll into view: on tvOS
    /// from the focused card, elsewhere from each card that appears.
    private func warmCards(after index: Int) {
        ArtworkLookahead.warmCards(after: index, in: items) { item in
            Self.cardArtwork(for: item, layout: layout, cardWidth: cardWidth, thumbnailCardWidth: thumbnailCardWidth)
        }
        #if os(tvOS)
        // Saved playback details can change these cards' badges.
        guard !showsSavedPlaybackMetadata else { return }
        TVCardBadges.shared.prepare(
            items.dropFirst(index + 1).prefix(ArtworkLookahead.cardsAhead),
            layout: layout, size: artworkSize, scale: displayScale, locale: locale
        )
        #endif
    }

    /// The artwork a card in a row of `layout` draws, and its size.
    static func cardArtwork(
        for item: SectionItem,
        layout: MediaRowLayout,
        cardWidth: CGFloat?,
        thumbnailCardWidth: CGFloat? = nil
    ) -> CardArtwork? {
        guard let url = layout == .thumbnail ? EpisodeThumbCard.imageURL(for: item) : item.posterUrl else { return nil }
        return CardArtwork(
            url: url,
            pointSize: artworkSize(layout: layout, cardWidth: cardWidth, thumbnailCardWidth: thumbnailCardWidth)
        )
    }

    @ViewBuilder
    private func mediaCard(for item: SectionItem) -> some View {
        switch layout {
        case .poster, .square:
            MediaCard(
                title: posterTitle(for: item),
                posterUrl: item.posterUrl ?? "",
                thumbhash: item.posterThumbhash,
                episodeWatchState: item.isEpisodeItem ? EpisodeWatchState(sectionItem: item) : nil,
                imageIsEpisodeStill: item.posterIsEpisodeStill,
                mediaType: item.type,
                year: item.year,
                subtitle: EpisodeCardCaption.line(for: item, locale: locale)
                    ?? CardYears.caption(for: item, locale: locale),
                progress: showProgress ? item.cardProgress : nil,
                userState: item.userState,
                overlayData: OverlayData.from(item),
                action: { onItemTap(item.contentId) },
                playAction: playAction(for: item),
                focusedItemId: rowFocusBinding,
                contentId: item.contentId,
                detailSeedSource: .section(item),
                contextPlayTitle: contextPlayTitle(for: item),
                contextDetailTitle: contextDetailTitle(for: item),
                onOpenContextDetail: contextDetailAction(for: item),
                onRemoveFromContinueWatching: continueWatchingRemovalAction(for: item),
                onSetWatched: watchedToggleAction(for: item),
                aspect: layout == .square ? .square : .poster,
                cardWidthOverride: cardWidth,
                episodeAccessibilityLabel: episodeAccessibilityLabel(for: item)
            )
        case .thumbnail:
            EpisodeThumbCard(
                item: item,
                showProgress: showProgress,
                action: { onItemTap(item.contentId) },
                usesProvidedTapAction: usesProvidedThumbnailTapAction,
                playAction: playAction(for: item),
                focusedItemId: rowFocusBinding,
                contextPlayTitle: contextPlayTitle(for: item),
                contextDetailTitle: contextDetailTitle(for: item),
                onOpenContextDetail: contextDetailAction(for: item),
                onRemoveFromContinueWatching: continueWatchingRemovalAction(for: item),
                onSetWatched: watchedToggleAction(for: item),
                showsSavedPlaybackMetadata: showsSavedPlaybackMetadata,
                baseCardWidth: thumbnailCardWidth
            )
        }
    }

    /// The artwork size of the row's cards.
    private var artworkSize: CGSize {
        Self.artworkSize(layout: layout, cardWidth: cardWidth, thumbnailCardWidth: thumbnailCardWidth)
    }

    static func artworkSize(layout: MediaRowLayout, cardWidth: CGFloat?, thumbnailCardWidth: CGFloat? = nil) -> CGSize {
        switch layout {
        case .poster: MediaCard.artworkSize(cardWidthOverride: cardWidth, aspect: .poster)
        case .square: MediaCard.artworkSize(cardWidthOverride: cardWidth, aspect: .square)
        case .thumbnail: EpisodeThumbCard.artworkSize(baseWidth: thumbnailCardWidth)
        }
    }

    /// tvOS: bind every card to the row's @FocusState so the row can
    /// drive focus to a specific item via `defaultFocus(..)` or by
    /// setting `focusedItemId` directly (from the `focusRequest` kick).
    /// iOS doesn't have focus targets, so cards skip the binding.
    private var rowFocusBinding: FocusState<String?>.Binding? {
        #if os(tvOS)
        return $focusedItemId
        #else
        return nil
        #endif
    }

    private func playAction(for item: SectionItem) -> (() -> Void)? {
        #if os(tvOS)
        guard SiloMediaType.isDirectlyPlayable(item.type), let onItemPlay else { return nil }
        return { onItemPlay(item) }
        #else
        return nil
        #endif
    }

    private func continueWatchingRemovalAction(for item: SectionItem) -> (() -> Void)? {
        guard let onRemoveFromContinueWatching, HomeDismissal(item) != nil else { return nil }
        return {
            #if os(tvOS)
            preserveFocusForContextMutation(on: item)
            #endif
            onRemoveFromContinueWatching(item)
        }
    }

    private func contextPlayTitle(for item: SectionItem) -> String? {
        guard showsPlayInContextMenu,
              SiloMediaType.isDirectlyPlayable(item.type),
              onItemPlay != nil else { return nil }
        return AppLanguage.string((item.positionSeconds ?? 0) > 0 ? .cardMenuResume : .cardMenuPlay, locale: locale)
    }

    private func contextDetailAction(for item: SectionItem) -> (() -> Void)? {
        guard let onOpenContextDetail else { return nil }
        return { onOpenContextDetail(item) }
    }

    private func contextDetailTitle(for item: SectionItem) -> String? {
        guard onOpenContextDetail != nil else { return nil }
        let type = item.type.lowercased()
        if SiloMediaType.isSeries(type) || type == "episode" || type == "season" {
            return "Go to Series Page"
        }
        if SiloMediaType.isMovieLibrary(type) {
            return "Go to Movie Page"
        }
        return "Go to Details"
    }

    private func watchedToggleAction(for item: SectionItem) -> ((Bool) async -> Bool)? {
        guard let onSetWatched else { return nil }
        return { played in
            #if os(tvOS)
            await MainActor.run {
                preserveFocusForContextMutation(on: item)
            }
            #endif
            return await onSetWatched(item, played)
        }
    }

    #if os(tvOS)
    /// Context-menu dismissal briefly leaves the originating button without a
    /// focus owner even when the mutation keeps that card in the row. Reclaim
    /// the same card through the dismissal window. If the mutation removes it,
    /// `restoreFocusAfterItemRemoval` increments the shared generation and
    /// takes over with the neighboring card at the same visual index.
    private func preserveFocusForContextMutation(on item: SectionItem) {
        guard focusRestorationOwner?.isOwner == true
                || lastFocusedItemId == item.contentId else { return }

        focusRestorationOwner?.claim()
        lastFocusedItemId = item.contentId
        focusRestorationGeneration += 1
        let generation = focusRestorationGeneration
        claimContextMutationFocus(
            item.contentId,
            generation: generation
        )
    }

    private func claimContextMutationFocus(
        _ itemId: String,
        generation: Int,
        attempt: Int = 0
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard generation == focusRestorationGeneration,
                  lastFocusedItemId == itemId else { return }

            // The host may briefly see the top bar as focused while tvOS closes
            // the context menu. This explicit mutation still owns restoration.
            focusRestorationOwner?.claim()
            focusedItemId = itemId

            guard attempt < 8 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                guard generation == focusRestorationGeneration,
                      lastFocusedItemId == itemId,
                      focusedItemId != itemId else { return }
                claimContextMutationFocus(
                    itemId,
                    generation: generation,
                    attempt: attempt + 1
                )
            }
        }
    }
    #endif

    /// Caption for a poster card. Episodes are captioned with the series name;
    /// see `EpisodeCardCaption.cardTitle(for:)`.
    private func posterTitle(for item: SectionItem) -> String {
        EpisodeCardCaption.cardTitle(for: item)
    }

    /// Episode context for accessibility when a poster is captioned with its
    /// series title.
    private func episodeAccessibilityLabel(for item: SectionItem) -> String? {
        EpisodeCardCaption.accessibilityLabel(for: item, locale: locale)
    }

    // MARK: - Metrics

    /// Title to the top of the cards. Off tvOS it matches Home's rows, so a
    /// row's cards start at the same height on every page.
    private var rowVerticalSpacing: CGFloat {
        #if os(tvOS)
        return 20
        #else
        return HomeFeedMetrics.headerGap
        #endif
    }

    private var headerIconSize: CGFloat {
        #if os(tvOS)
        return 32
        #else
        return 16
        #endif
    }

    private var headerIconSpacing: CGFloat {
        #if os(tvOS)
        return 14
        #else
        return 6
        #endif
    }

    private var cardSpacing: CGFloat {
        #if os(tvOS)
        return 40
        #else
        return SiloTheme.spacing
        #endif
    }

    /// Vertical padding on the row content so focus lift doesn't clip.
    private var verticalCardPadding: CGFloat {
        #if os(tvOS)
        if let cardVerticalPadding {
            return cardVerticalPadding
        }

        return 24
        #else
        return 0
        #endif
    }
}

#if os(tvOS)
/// Observe the shared restoration owner outside the strip, just as we do
/// the focused card. Moving down one row otherwise redraws every live row.
struct TVRowRestorationObserver: ViewModifier {
    let row: TVRowRestoration?
    let didLoseOwnership: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: row?.isOwner == true) { _, ownsFocus in
            if !ownsFocus { didLoseOwnership() }
        }
    }
}

/// Reports the card that takes focus. The row's body still runs on every
/// move; `TVFocusContent` keeps that from rebuilding its cards.
struct TVRowFocusObserver: ViewModifier {
    let focusedItemId: FocusState<String?>.Binding
    let onItemFocus: (String) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: focusedItemId.wrappedValue) { _, itemId in
            if let itemId { onItemFocus(itemId) }
        }
    }
}

/// Bridges the row's boundary up/down move commands to the host. Only
/// attaches an `onMoveCommand` when at least one handler is supplied, so a
/// row that should stay out of the focus path (e.g. a non-paged row)
/// never intercepts the commands the focus engine needs for normal
/// row-to-row movement.
struct TVRowMoveHandler: ViewModifier {
    let onMoveUp: (() -> Void)?
    let onMoveDown: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if onMoveUp != nil || onMoveDown != nil {
            content.onMoveCommand { direction in
                switch direction {
                case .up: onMoveUp?()
                case .down: onMoveDown?()
                default: break
                }
            }
        } else {
            content
        }
    }
}

extension View {
    /// Routes both initial and user-initiated (d-pad) focus into the
    /// row's first card. The `.userInitiated` priority is the bit that
    /// `prefersDefaultFocus(_:in:)` lacks — it makes default focus win
    /// over geometric proximity on d-pad entry. See docs/tvos-focus.md
    /// (default focus with `.userInitiated`).
    @ViewBuilder
    func applyDefaultFirstItemFocus(
        enabled: Bool,
        binding: FocusState<String?>.Binding,
        firstItemId: String?,
        priority: DefaultFocusEvaluationPriority
    ) -> some View {
        if enabled, let firstItemId {
            self.defaultFocus(binding, firstItemId, priority: priority)
        } else {
            self
        }
    }
}
#endif
