#if !os(tvOS)
import SwiftUI

/// One horizontal rail. Shared by every variant so the differences between
/// layouts stay structural rather than incidental.
struct HomeFeedRow: View {
    let section: ResolvedSection
    /// Opens the row's full page from its title and a trailing Explore all
    /// card, unless the row already shows all of it.
    var onExploreAll: (() -> Void)? = nil
    /// Long-press actions, forwarded to every card in the row.
    var onRemoveFromContinueWatching: ((SectionItem) -> Void)? = nil
    var onSetWatched: ((SectionItem, Bool) async -> Bool)? = nil
    /// Long-press quick customization actions on the section header.
    var onMoveToTop: (() -> Void)? = nil
    var onHideRow: (() -> Void)? = nil
    var onCustomizeHome: (() -> Void)? = nil
    @State private var visibleItemId: String?
    @Environment(AppRouter.self) private var router
    @Environment(\.browseLibraryId) private var browseLibraryId
    /// The app language, so a switch re-renders the title.
    @Environment(\.locale) private var locale
    @Environment(\.homeFeedCardWidths) private var cardWidths

    /// The widths this row's cards draw at: the page's, where it sets them,
    /// after the Poster Size setting.
    private var rowStillWidth: CGFloat { Self.stillWidth(cardWidths) }
    private var rowPosterWidth: CGFloat { Self.posterWidth(cardWidths) }

    /// Nil when the row already shows all its page would.
    private var exploreAll: (() -> Void)? {
        section.showsWholeSection ? nil : onExploreAll
    }

    private var isResume: Bool { HomeFeed.isResume(section) }
    private var usesStills: Bool { Self.usesStills(section) }
    private var isAudiobookRow: Bool { Self.isAudiobookRow(section) }

    /// Resume rows render as 16:9 stills — showing where you are inside a
    /// runtime is the entire job of the row, and a 2:3 poster can't do it.
    /// "Next Up" is episode-shaped for the same reason. Audiobook rows are
    /// the exception: their art is square with no backdrop, so a still would
    /// crop the cover — they keep the square poster card, which carries its
    /// own progress rail on resume rows.
    private static func usesStills(_ section: ResolvedSection) -> Bool {
        guard !isAudiobookRow(section) else { return false }
        if HomeFeed.isResume(section) { return true }
        return section.isNextUpSection
            && section.items.contains { $0.type.lowercased() == "episode" }
    }

    private static func isAudiobookRow(_ section: ResolvedSection) -> Bool {
        !section.items.isEmpty && section.items.allSatisfy(\.isAudiobook)
    }

    private static func stillWidth(_ cardWidths: HomeFeedCardWidths?) -> CGFloat {
        (cardWidths?.still ?? HomeFeedMetrics.stillWidth) * posterScale
    }

    /// Width of a poster card in a row, after the Poster Size setting.
    static func posterWidth(_ cardWidths: HomeFeedCardWidths?) -> CGFloat {
        (cardWidths?.poster ?? HomeFeedMetrics.posterWidth) * posterScale
    }

    private static var posterScale: CGFloat {
        UICustomizationPreferences.shared.cardPresentation.posterSize.scale
    }

    /// The artwork a card in `section`'s row draws, and its size on a page
    /// that sets `cardWidths` (nil for the phone's).
    static func cardArtwork(
        for item: SectionItem, in section: ResolvedSection, cardWidths: HomeFeedCardWidths?
    ) -> CardArtwork? {
        if usesStills(section) {
            return CardArtwork(
                url: EpisodeThumbCard.imageURL(for: item),
                pointSize: HomeStillCard.artworkSize(width: stillWidth(cardWidths))
            )
        }
        guard let url = item.posterUrl else { return nil }
        return CardArtwork(
            url: url,
            pointSize: HomePosterCard.artworkSize(
                width: posterWidth(cardWidths), aspect: isAudiobookRow(section) ? .square : .poster
            )
        )
    }

    var body: some View {
        if section.holdsCollections {
            HomeCollectionsRow(
                section: section,
                onMoveToTop: onMoveToTop,
                onHideRow: onHideRow,
                onCustomizeHome: onCustomizeHome
            )
        } else {
            VStack(alignment: .leading, spacing: HomeFeedMetrics.headerGap) {
                HomeSectionHeader(
                    title: section.displayTitle(in: locale),
                    icon: isResume ? "play.circle.fill" : nil,
                    action: exploreAll,
                    onMoveToTop: onMoveToTop,
                    onHideRow: onHideRow,
                    onCustomizeHome: onCustomizeHome
                )

                rowScroller
            }
        }
    }

    @ViewBuilder
    private var rowScroller: some View {
        cardsScroll
            .mediaRailScrolling()
            .scrollPosition(id: $visibleItemId, anchor: HorizontalMediaRailLayout.scrollAnchor)
            .onAppear {
                let initialId = validSelectionId(
                    preferred: visibleItemId ?? section.items.first?.contentId
                )
                visibleItemId = initialId
            }
            .onChange(of: section.items.map(\.contentId)) { oldIds, newIds in
                visibleItemId = Self.scrollAnchorId(keeping: visibleItemId, from: oldIds, to: newIds)
            }
    }

    /// The card a row stays parked on when its items change. Removing the card
    /// at the scroll anchor keeps the row where it was by settling on the card
    /// that slid into its place, or the one before it when it was last, rather
    /// than sending the row back to its start.
    static func scrollAnchorId(keeping currentId: String?, from oldIds: [String], to newIds: [String]) -> String? {
        // A refresh can prepend titles. A row still at its start should
        // show them instead of following the old first card offscreen.
        guard let currentId, currentId != oldIds.first else { return newIds.first }
        if newIds.contains(currentId) { return currentId }
        guard let oldIndex = oldIds.firstIndex(of: currentId) else { return newIds.first }
        let remaining = Set(newIds)
        return oldIds[oldIndex...].first(where: remaining.contains)
            ?? oldIds[..<oldIndex].last(where: remaining.contains)
            ?? newIds.first
    }

    private var cardsScroll: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: HorizontalMediaRailLayout.cardAlignment, spacing: HomeFeedMetrics.cardSpacing) {
                ForEach(section.items) { item in
                    Group {
                        if usesStills {
                            HomeStillCard(
                                item: item,
                                width: rowStillWidth,
                                opensResumeContext: isResume,
                                onRemoveFromContinueWatching: removalAction(for: item),
                                onSetWatched: watchedAction(for: item)
                            )
                        } else {
                            HomePosterCard(
                                item: item,
                                width: rowPosterWidth,
                                showsProgress: isResume,
                                opensResumeContext: isResume,
                                aspect: isAudiobookRow ? .square : .poster,
                                episodeAccessibilityLabel: episodeAccessibilityLabel(for: item),
                                onRemoveFromContinueWatching: removalAction(for: item),
                                onSetWatched: watchedAction(for: item)
                            )
                        }
                    }
                    .id(item.contentId)
                    .onAppear {
                        warmCards(after: item)
                        DetailPrewarmer.shared.offer(prewarmTarget(for: item), router: router)
                    }
                    .onDisappear { DetailPrewarmer.shared.withdraw(prewarmTarget(for: item)) }
                }
                if let exploreAll, !section.items.isEmpty {
                    SectionExploreAllCard(
                        size: usesStills
                            ? HomeStillCard.artworkSize(width: rowStillWidth)
                            : HomePosterCard.artworkSize(width: rowPosterWidth, aspect: isAudiobookRow ? .square : .poster),
                        cornerRadius: usesStills ? HomeFeedMetrics.stillRadius : HomeFeedMetrics.posterRadius,
                        rowTitle: section.displayTitle(in: locale),
                        action: exploreAll
                    )
                }
            }
            .scrollTargetLayout()
            .phoneMediaRailBounds(includePad: true)
            .mouseDragScrolling()
        }
        .contentMargins(.horizontal, HomeFeedMetrics.gutter, for: .scrollContent)
        .scrollClipDisabled()
    }

    /// Decode the next cards before a swipe brings them into view.
    private func warmCards(after item: SectionItem) {
        guard let index = section.items.firstIndex(where: { $0.id == item.id }) else { return }
        ArtworkLookahead.warmCards(after: index, in: section.items) {
            Self.cardArtwork(for: $0, in: section, cardWidths: cardWidths)
        }
    }

    /// The page this row's card opens, matching the card tap.
    private func prewarmTarget(for item: SectionItem) -> DetailPrewarmTarget? {
        .homeCard(item, opensResumeContext: isResume, libraryId: browseLibraryId)
    }

    private func validSelectionId(preferred: String?) -> String? {
        guard let preferred,
              section.items.contains(where: { $0.contentId == preferred }) else {
            return section.items.first?.contentId
        }
        return preferred
    }

    /// Episode context for accessibility when episode-discovery cards are
    /// visually captioned with their series name.
    private func episodeAccessibilityLabel(for item: SectionItem) -> String? {
        EpisodeCardCaption.accessibilityLabel(for: item, locale: locale)
    }

    /// Removal is only offered where it means something: Continue Watching
    /// or a separate Next Up row, on a card the server can dismiss.
    private func removalAction(for item: SectionItem) -> (() -> Void)? {
        guard section.offersHomeDismissal, HomeDismissal(item) != nil,
              let onRemoveFromContinueWatching else { return nil }
        return { onRemoveFromContinueWatching(item) }
    }

    private func watchedAction(for item: SectionItem) -> ((Bool) async -> Bool)? {
        guard let onSetWatched else { return nil }
        return { played in await onSetWatched(item, played) }
    }
}
#endif
