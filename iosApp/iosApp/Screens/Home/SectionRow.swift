import SwiftUI

extension ResolvedSection {
    var isContinueWatchingSection: Bool {
        let type = sectionType.lowercased()
        return type == "continue_watching" || type == "in_progress"
    }

    /// The row without books in progress, for a profile that turned Show
    /// Audiobooks off. Continue Listening is a continue row of books alone;
    /// it goes entirely.
    func hidingContinueListening() -> ResolvedSection? {
        guard isContinueWatchingSection, items.contains(where: \.isBookOrAudiobook) else { return self }
        let kept = items.filter { !$0.isBookOrAudiobook }
        return kept.isEmpty ? nil : replacingItems(kept)
    }

    /// The dedicated Next Up row. Matched exactly: `next_in_series` (books)
    /// also contains "next" and must stay a poster row.
    var isNextUpSection: Bool {
        sectionType.lowercased() == "next_up"
    }

    /// Rows whose cards Home can dismiss: Continue Watching, and Next Up
    /// when the profile shows it as its own row.
    var offersHomeDismissal: Bool {
        isContinueWatchingSection || isNextUpSection
    }

    /// Whether the row already shows every card its full page would, so it
    /// gets no Explore all card and no title link.
    ///
    /// Only Continue Watching can tell. Its `total_count` is the list's own
    /// size, and the server keeps reading the list until the row is full, so
    /// a row shorter than its limit is the whole list. Other rows keep the
    /// card even when short. Home drops titles another row already shows and
    /// counts what is left, and Next Up is cut at its limit before dismissed
    /// series are dropped, so their page can hold more than the row and its
    /// count.
    var showsWholeSection: Bool {
        guard isContinueWatchingSection, let totalCount else { return false }
        let sentLimit = itemLimit.flatMap { $0 > 0 ? $0 : nil } ?? SectionRowLimit.cards
        let limit = min(SectionRowLimit.cards, sentLimit)
        return items.count < limit && totalCount <= items.count
    }
}

/// A single section row on the home screen.
/// Wraps MediaRow and handles "continue watching" progress display.
/// Picks the thumbnail layout for episode-centric sections (Next Up,
/// and Continue Watching resume rows).
struct SectionRow: View {
    let section: ResolvedSection
    /// Destination ID plus the card that initiated navigation. Continue
    /// Watching may substitute a parent Series ID while retaining the episode
    /// card as context for the detail route seed.
    let onItemTap: (_ destinationContentId: String, _ item: SectionItem) -> Void
    /// Opens the row's full page; see `MediaRow.onExploreAll`.
    var onExploreAll: (() -> Void)? = nil
    var onRemoveFromContinueWatching: ((SectionItem) -> Void)? = nil
    var onSetWatched: ((SectionItem, Bool) async -> Bool)? = nil
    var prefersDefaultFocusOnFirstItem: Bool = false
    /// Forwarded to `MediaRow` — see `MediaRow.defaultFocusPriority`.
    var defaultFocusPriority: DefaultFocusEvaluationPriority = .userInitiated
    /// Programmatic focus kick forwarded to the underlying `MediaRow` — used
    /// when an unrelated view (e.g. the tvOS top menu) hands focus down into
    /// this row rather than the user d-padding into it.
    var focusRequest: Int = 0
    /// Optional exact item target for the programmatic focus kick.
    var focusRequestItemId: String? = nil
    /// tvOS detail-pop token forwarded to `MediaRow`; the row's ownership gate
    /// ensures only the launch row restores its exact previously focused card.
    var detailReturnFocusRequest: Int = 0
    var onMoveUp: (() -> Void)? = nil
    /// tvOS-only: card-focus reports forwarded from `MediaRow` so hosts
    /// can drive the Skyline focus marquee with `(item, row title)`.
    var onItemFocus: ((SectionItem) -> Void)? = nil
    /// tvOS-only: forwarded to `MediaRow.onExploreAllFocus`.
    var onExploreAllFocus: (() -> Void)? = nil
    /// tvOS-only: a row of collections reports the card that took focus,
    /// as `onItemFocus` does for a row of titles.
    var onCollectionFocus: ((SectionCollectionCard) -> Void)? = nil
    /// Optional poster card width forwarded to `MediaRow` —
    /// Skyline's dense landing rows (§5.6) pass a compact width.
    var cardWidth: CGFloat? = nil
    /// Optional tvOS card-strip padding override. Skyline uses this to keep
    /// the focused row short enough for the next row title preview.
    var cardVerticalPadding: CGFloat? = nil
    /// Down at the row boundary — forwarded to `MediaRow` for the section pager.
    var onMoveDown: (() -> Void)? = nil
    /// Live tvOS ownership gate for context-menu focus restoration.
    var focusRestorationOwner: TVRowRestoration? = nil
    /// Reports watched changes for rows without an owning model's handler.
    @State private var watchedFeedback = MediaActionFeedback()

    @Environment(\.browseLibraryId) private var browseLibraryId
    #if os(tvOS)
    @Environment(AppRouter.self) private var router
    @Environment(AudioPlaybackStore.self) private var audioStore
    #endif
    /// The app language, so a switch re-renders the title.
    @Environment(\.locale) private var locale
    @Environment(\.allowsDirectPlayback) private var allowsDirectPlayback
    #if os(iOS)
    @Environment(\.homeFeedCardWidths) private var cardWidths
    #endif

    private var isContinueWatching: Bool {
        section.isContinueWatchingSection
    }

    private var isEpisodeRow: Bool { Self.isEpisodeRow(section) }

    private var layout: MediaRowLayout { Self.layout(for: section) }

    /// True when the row should render 16:9 episode stills instead of posters.
    /// Only Next Up and Continue Watching do. Every other row, including
    /// episode-discovery rows such as Recently Released Episodes and Recently
    /// Added TV, renders posters with an S·E caption, like the rest of Home.
    /// tvOS Skyline keeps Continue Watching as a still-based resume row even
    /// when it holds only movies; iOS/iPadOS/macOS use stills there only when
    /// the row holds episodes.
    private static func isEpisodeRow(_ section: ResolvedSection) -> Bool {
        if section.isNextUpSection { return true }
        #if os(tvOS)
        return section.isContinueWatchingSection
        #else
        return section.isContinueWatchingSection
            && section.items.contains(where: { $0.type.lowercased() == "episode" })
        #endif
    }

    /// The card shape a section's row uses. Books have no stills, so a row
    /// made entirely of them (Continue Listening) shows upright covers on
    /// every platform.
    static func layout(for section: ResolvedSection) -> MediaRowLayout {
        if !section.items.isEmpty, section.items.allSatisfy(\.isBookOrAudiobook) { return .poster }
        return isEpisodeRow(section) ? .thumbnail : .poster
    }

    /// Library and recommendation rows draw their episode stills (Next Up)
    /// at Home's still width. tvOS keeps the shared Skyline thumbnail width.
    static var thumbnailCardWidth: CGFloat? {
        #if os(tvOS)
        nil
        #else
        HomeFeedMetrics.stillWidth
        #endif
    }

    private var effectivePosterCardWidth: CGFloat? {
        #if os(iOS)
        cardWidth ?? cardWidths?.poster
        #else
        cardWidth
        #endif
    }

    private var effectiveThumbnailCardWidth: CGFloat? {
        #if os(iOS)
        cardWidths?.still ?? Self.thumbnailCardWidth
        #else
        Self.thumbnailCardWidth
        #endif
    }

    private var showProgress: Bool {
        isContinueWatching || isEpisodeRow
    }

    var body: some View {
        #if os(tvOS)
        if section.holdsCollections {
            collectionsRow
        } else {
            mediaRow
        }
        #else
        // Continue Watching uses Home's row on every page, so a library's
        // resume cards keep Home's stills, size and play button. A row of
        // collections does too, so its cards match on every page.
        if section.holdsCollections {
            HomeCollectionsRow(section: section)
        } else if isContinueWatching {
            HomeFeedRow(
                section: section,
                onExploreAll: onExploreAll,
                onRemoveFromContinueWatching: onRemoveFromContinueWatching,
                onSetWatched: { item, played in
                    await setWatched(item, played: played)
                }
            )
            .mediaActionFeedback(watchedFeedback)
        } else {
            mediaRow
        }
        #endif
    }

    #if os(tvOS)
    /// No Explore all card: each collection is its own page.
    private var collectionsRow: some View {
        TVCollectionsRow(
            section: section,
            prefersDefaultFocusOnFirstItem: prefersDefaultFocusOnFirstItem,
            defaultFocusPriority: defaultFocusPriority,
            focusRequest: focusRequest,
            detailReturnFocusRequest: detailReturnFocusRequest,
            onMoveUp: onMoveUp,
            onCollectionFocus: onCollectionFocus,
            cardWidth: cardWidth,
            cardVerticalPadding: cardVerticalPadding,
            onMoveDown: onMoveDown,
            focusRestorationOwner: focusRestorationOwner
        )
    }
    #endif

    private var mediaRow: some View {
        MediaRow(
            title: section.displayTitle(in: locale),
            items: section.items,
            onItemTap: selectItem,
            onItemPlay: allowsDirectPlayback ? playItem : nil,
            onExploreAll: section.showsWholeSection ? nil : onExploreAll,
            showProgress: showProgress,
            icon: isContinueWatching ? "play.circle.fill" : nil,
            layout: layout,
            prefersDefaultFocusOnFirstItem: prefersDefaultFocusOnFirstItem,
            defaultFocusPriority: defaultFocusPriority,
            focusRequest: focusRequest,
            focusRequestItemId: focusRequestItemId,
            detailReturnFocusRequest: detailReturnFocusRequest,
            onRemoveFromContinueWatching: section.offersHomeDismissal ? onRemoveFromContinueWatching : nil,
            onOpenContextDetail: nil,
            showsPlayInContextMenu: isContinueWatching,
            // Home is the only caller with a removal handler.
            showsSavedPlaybackMetadata: isContinueWatching && onRemoveFromContinueWatching != nil,
            onSetWatched: { item, played in
                await setWatched(item, played: played)
            },
            onMoveUp: onMoveUp,
            onItemFocus: onItemFocus,
            onExploreAllFocus: onExploreAllFocus,
            cardWidth: effectivePosterCardWidth,
            thumbnailCardWidth: effectiveThumbnailCardWidth,
            cardVerticalPadding: cardVerticalPadding,
            onMoveDown: onMoveDown,
            focusRestorationOwner: focusRestorationOwner
        )
        .mediaActionFeedback(watchedFeedback)
    }

    private func playItem(_ item: SectionItem) {
        #if os(tvOS)
        audioStore.play(
            item.identity, named: item.title, posterUrl: item.posterUrl, libraryId: browseLibraryId,
            openPage: { selectItem(item.contentId) }
        ) {
            router.presentPlayer(
                contentId: item.contentId,
                libraryId: browseLibraryId,
                resumePosition: item.positionSeconds,
                prefersLastUsedVersion: isContinueWatching,
                posterURL: item.posterUrl,
                backdropURL: item.backdropUrl
            )
        }
        #endif
    }

    /// Continue Watching Select opens context instead of immediately playing:
    /// episodes land on their parent Series with the exact season and episode
    /// active, while movies retain their own detail page. Direct Resume/Play
    /// remains available from the remote Play/Pause command and long press.
    private func selectItem(_ contentId: String) {
        guard let item = section.items.first(where: { $0.contentId == contentId }) else {
            return
        }

        onItemTap(contentId, item)
    }

    /// Home injects a model-owned mutation so its membership-driven rows and
    /// cache update immediately. Shared SectionRow callers use the card
    /// dispatcher and report its outcome here, because the card leaves
    /// reporting to whoever supplies its watched action.
    private func setWatched(_ item: SectionItem, played: Bool) async -> Bool {
        if let onSetWatched {
            return await onSetWatched(item, played)
        }

        let outcome = await MediaCardWatchedSync.setWatched(
            contentId: item.identity.finishedId, played: played, seriesId: item.identity.workId ?? item.seriesId,
            bookLibraryId: item.identity.finishedLibraryId(in: browseLibraryId)
        )
        // The card confirms an applied change itself; reporting it here too
        // would play the success haptic twice.
        guard outcome == .applied else {
            watchedFeedback.report(outcome)
            return false
        }
        NotificationCenter.default.post(name: .homeSectionsShouldRefresh, object: nil)
        return true
    }

}
