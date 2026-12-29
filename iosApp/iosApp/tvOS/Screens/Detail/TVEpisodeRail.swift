#if os(tvOS)
import SwiftUI

private enum EpisodeHomeHoverMetrics {
    static func leadingInset(for cardWidth: CGFloat) -> CGFloat {
        cardWidth * (TVCardOutlineButtonStyle.scale - 1) / 2 + 2
    }
}

/// Horizontal rail of episode cards. Series uses the anchored layout: the
/// focused card is pinned to the leading slot, and Select quick-plays. The
/// Watch Party picker uses the plain native-focus layout.
struct TVEpisodeRail: View {
    let episodes: [EpisodeListItem]
    let onSelect: (String) -> Void
    /// Optional Play action surfaced by the long-press context menu. Series
    /// supplies this even though its normal Select action also plays, keeping
    /// the context menu explicit and useful alongside watched-state actions.
    var onPlay: ((String) -> Void)? = nil
    var onFocusedEpisodeChange: ((String?) -> Void)? = nil
    var onSetWatched: ((_ contentId: String, _ played: Bool) async -> PersonalStateOutcome)? = nil
    var onSetFavorite: ((_ contentId: String, _ isFavorite: Bool) async -> PersonalStateOutcome)? = nil
    var onSetWatchlist: ((_ contentId: String, _ inWatchlist: Bool) async -> PersonalStateOutcome)? = nil
    /// When non-nil, the matching card is visually highlighted and anchored
    /// at first appearance.
    var currentContentId: String? = nil
    /// The series' episode labels; "air_date" names episodes by date.
    var episodeLabels: String? = nil
    var favoriteStates: [String: Bool] = [:]
    var watchlistStates: [String: Bool] = [:]
    /// Card width before the poster-size scale.
    var baseCardWidth: CGFloat = 480
    /// Still aspect ratio for the anchored layout.
    var cardHeightRatio: CGFloat = 9 / 16
    var cardSpacing: CGFloat = 54
    var anchorsFocusedCard = false
    /// While set, the plain rail claims focus on its entry card whenever the
    /// flag turns on or the entry card changes, retrying until a card holds
    /// focus, so a page whose episodes arrive after it opens still opens on
    /// its next episode.
    var claimsFocusOnAppear = false
    /// Explicit season-chip jumps scroll the existing carousel without
    /// taking focus from the chip. Loaded edges extend the same episode row.
    var scrollRequest = 0
    var scrollTargetContentId: String? = nil
    /// Non-zero changes move the selected card to `selectionTargetContentId`
    /// without moving focus into or out of the row.
    var selectionRequest = 0
    var selectionTargetContentId: String? = nil
    var isSelectingSeason = false
    var onRequestPrevious: (() -> Void)? = nil
    var onRequestNext: (() -> Void)? = nil
    /// Upcoming and missing episodes merged into `episodes`, by id.
    var gapEntries: [String: EpisodeGapEntry] = [:]
    var gaps: EpisodeGapsStore? = nil
    /// Markers for missing seasons the rail skips, merged into `episodes`,
    /// by id, and what selecting one does.
    var seasonMarkers: [String: SeasonGapMarker] = [:]
    var onSelectSeasonMarker: ((SeasonGapMarker) -> Void)? = nil

    private struct SeasonScrollUpdate: Equatable {
        let request: Int
        let episodeIds: [String]
    }
    @State private var appliedScrollRequest = 0
    /// Moves focus back to a folded run's stack (see `pendingFoldTarget`).
    /// Ends once the stack holds focus, the viewer moves focus elsewhere,
    /// or the rail goes away.
    @State private var foldFocusTask: Task<Void, Never>?
    @State private var foldFocusTarget: String?
    /// The checks in a row of the fold focus retry that found focus on its
    /// target since the last write there (see `EpisodeGapFoldFocus`).
    @State private var foldFocusChecks = 0
    @State private var scrollViewport = ScrollViewport()
    @State private var focusTrace = TVEpisodeRailFocusTrace()
    @State private var actions = CardActions()

    /// What the cards call, always from the rail's latest value. Moving to
    /// another episode updates the page a few times over; a card that held the
    /// page's closures itself would have to be rebuilt each time.
    private final class CardActions {
        var onSelect: (String) -> Void = { _ in }
        var onPlay: ((String) -> Void)?
        var onSetWatched: ((_ contentId: String, _ played: Bool) async -> PersonalStateOutcome)?
        var onSetFavorite: ((_ contentId: String, _ isFavorite: Bool) async -> PersonalStateOutcome)?
        var onSetWatchlist: ((_ contentId: String, _ inWatchlist: Bool) async -> PersonalStateOutcome)?
    }

    /// Own the actual viewport for both card moves and season jumps. Binding a
    /// second SwiftUI ScrollPosition replays its stale point when pages change.
    private final class ScrollViewport: NSObject {
        weak var scrollView: UIScrollView?
        private var intendedOffset: CGFloat?
        /// The anchored card's own position, before clamping. A card pinned
        /// against a short window's end returns to the leading slot once more
        /// pages load.
        private var anchorOffset: CGFloat?
        private var maximumOffset: CGFloat = 0
        private var motion: SeriesSeasonScroll?
        private var displayLink: CADisplayLink?

        func attach(_ scrollView: UIScrollView) {
            guard self.scrollView !== scrollView else { return }
            self.scrollView = scrollView
            if let intendedOffset { setOffset(intendedOffset) }
        }

        func move(to anchor: CGFloat, maximumOffset: CGFloat, timing: SeriesSeasonScroll.Timing?) {
            self.maximumOffset = maximumOffset
            anchorOffset = anchor
            let offset = SeriesSeasonScroll.clampedOffset(anchor, maximumOffset: maximumOffset)
            stopScroll()
            guard let scrollView else { setOffset(offset); return }
            guard let timing else { setOffset(offset); return }
            motion = SeriesSeasonScroll(
                startOffset: scrollView.contentOffset.x,
                targetOffset: offset,
                startedAt: CACurrentMediaTime(),
                timing: timing
            )
            let link = CADisplayLink(target: self, selector: #selector(advanceScroll))
            displayLink = link
            link.add(to: .main, forMode: .common)
        }

        /// Page changes shift coordinates, including any in-flight card move,
        /// without starting another animation or changing its completion time.
        func rebase(by shift: CGFloat, maximumOffset: CGFloat) {
            self.maximumOffset = maximumOffset
            anchorOffset = anchorOffset.map { $0 + shift }
            motion?.rebase(by: shift)
            if let anchorOffset, let current = motion {
                // A page that lets a clamped move reach its card redirects
                // the move instead of jumping to the card when it ends.
                let target = SeriesSeasonScroll.clampedOffset(anchorOffset, maximumOffset: maximumOffset)
                if abs(target - current.targetOffset) > 0.5 {
                    motion?.retarget(to: target, at: CACurrentMediaTime())
                }
            }
            if motion == nil, let anchorOffset {
                setOffset(anchorOffset)
            } else if let offset = intendedOffset ?? scrollView?.contentOffset.x {
                setOffset(offset + shift)
            }
        }

        private func setOffset(_ offset: CGFloat) {
            // Use the new model geometry; UIScrollView.contentSize can still
            // describe the old lazy page during insertion or eviction.
            let offset = SeriesSeasonScroll.clampedOffset(offset, maximumOffset: maximumOffset)
            intendedOffset = offset
            guard let scrollView else { return }
            scrollView.setContentOffset(
                CGPoint(x: offset, y: scrollView.contentOffset.y), animated: false
            )
        }

        /// Lazy layout and the focus engine's own reveal can both write the
        /// content offset. The rail owns the anchored position, so reconcile
        /// those writes with the latest target instead of settling twice.
        func reconcileOffset() {
            guard motion == nil, let intendedOffset, let scrollView,
                  abs(scrollView.contentOffset.x - intendedOffset) > 0.5 else { return }
            setOffset(intendedOffset)
        }

        /// Lands an in-flight season jump at its target. Focus entering the
        /// row mid-jump must find the anchored card where it will rest, not
        /// wherever the animation happened to be.
        func finishScroll() {
            guard let motion else { return }
            stopScroll()
            setOffset(anchorOffset ?? motion.targetOffset)
        }

        @objc private func advanceScroll(_ link: CADisplayLink) {
            guard let motion, scrollView != nil else { stopScroll(); return }
            setOffset(motion.offset(at: link.timestamp))
            if motion.isComplete(at: link.timestamp) {
                stopScroll()
                // Pages that loaded mid-move may have made room for the anchor.
                if let anchorOffset { setOffset(anchorOffset) }
            }
        }

        func stopScroll() {
            displayLink?.invalidate()
            displayLink = nil
            motion = nil
        }
    }

    @FocusState private var focusedCardId: String?
    /// The plain rail centers the current card once. Returning from a pushed
    /// page re-runs onAppear and must not scroll away from the focused card.
    @State private var hasCenteredCurrent = false
    /// Re-entering the plain rail returns to the card the viewer last focused.
    @State private var lastFocusedCardId: String?
    @Namespace private var anchoredFocusScope
    /// The card the anchored row is positioned on: the focused card while the
    /// row has focus, otherwise the last one it selected or scrolled to.
    @State private var anchoredContentId: String?
    @State private var uiCustomization = UICustomizationPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    var body: some View {
        let _ = updateActions()
        if anchorsFocusedCard {
            anchoredRail
        } else {
            legacyRail
        }
    }

    private func updateActions() {
        actions.onSelect = onSelect
        actions.onPlay = onPlay
        actions.onSetWatched = onSetWatched
        actions.onSetFavorite = onSetFavorite
        actions.onSetWatchlist = onSetWatchlist
    }

    private var legacyEntryContentId: String? {
        if let lastFocusedCardId, episodes.contains(where: { $0.contentId == lastFocusedCardId }) {
            return lastFocusedCardId
        }
        return currentContentId
    }

    private var legacyRail: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: cardSpacing) {
                    let spoilers = EpisodeSpoilerPreferences.shared.settings
                    ForEach(episodes) { episode in
                        episodeCard(episode, spoilers: spoilers)
                            .id(episode.contentId)
                            .focused($focusedCardId, equals: episode.contentId)
                    }
                }
                .padding(.vertical, 12)
            }
            .focusSection()
            // Entering the row lands on the last focused card, else the
            // current episode.
            .defaultFocus($focusedCardId, legacyEntryContentId, priority: .userInitiated)
            .scrollClipDisabled()
            .onChange(of: focusedCardId) { _, contentId in
                if let contentId { lastFocusedCardId = contentId }
                onFocusedEpisodeChange?(contentId)
            }
            .onDisappear {
                onFocusedEpisodeChange?(nil)
            }
            .onAppear {
                guard !hasCenteredCurrent, let id = currentContentId else { return }
                hasCenteredCurrent = true
                // Next tick, so the LazyHStack has made the card first.
                DispatchQueue.main.async {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
            // Keyed to the parent's current intent and entry card, so a viewer
            // moving to the season row, or a new entry card, cancels retries
            // aimed at the old one.
            .task(id: EntryFocusClaim(isRequested: claimsFocusOnAppear, contentId: legacyEntryContentId)) {
                await claimEntryFocus()
            }
        }
    }

    private struct EntryFocusClaim: Equatable {
        let isRequested: Bool
        let contentId: String?
    }

    /// Claims the entry card, then re-asserts until the claim sticks. The
    /// focus engine silently drops a write to a card lazy layout has not
    /// mounted yet, and one made while a pushed page is still animating in.
    /// Stops once any card holds focus, so a viewer already moving along the
    /// row keeps their place.
    private func claimEntryFocus() async {
        guard claimsFocusOnAppear, let id = legacyEntryContentId else { return }
        for _ in 0..<12 {
            await Task.yield()
            guard !Task.isCancelled, focusedCardId == nil else { return }
            focusedCardId = id
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    @ViewBuilder
    private func episodeCard(_ episode: EpisodeListItem, spoilers: EpisodeSpoilerSettings) -> some View {
        if let marker = seasonMarkers[episode.contentId] {
            TVSeasonGapMarkerCard(
                marker: marker,
                onSelect: { onSelectSeasonMarker?(marker) },
                baseCardWidth: baseCardWidth,
                posterSize: uiCustomization.cardPresentation.posterSize,
                cardHeightRatio: cardHeightRatio
            )
        } else if let gaps, let entry = gapEntries[episode.contentId] {
            switch entry {
            case .gap(let gap):
                TVEpisodeGapCard(
                    gap: gap,
                    store: gaps,
                    episodeLabels: episodeLabels,
                    baseCardWidth: baseCardWidth,
                    posterSize: uiCustomization.cardPresentation.posterSize,
                    cardHeightRatio: cardHeightRatio
                )
            // One branch for both, so the stack and the Fold card that
            // replaces it are the same view and keep focus.
            case .stack(let stack), .fold(let stack):
                TVEpisodeGapRunCard(
                    stack: stack,
                    cardId: episode.contentId,
                    isUnfolded: entry.isFold,
                    store: gaps,
                    baseCardWidth: baseCardWidth,
                    posterSize: uiCustomization.cardPresentation.posterSize,
                    cardHeightRatio: cardHeightRatio
                )
            }
        } else {
            regularEpisodeCard(episode, spoilers: spoilers)
        }
    }

    private func regularEpisodeCard(_ episode: EpisodeListItem, spoilers: EpisodeSpoilerSettings) -> some View {
        let actions = actions
        return TVEpisodeCard(
            episode: episode,
            spoilers: spoilers,
            isCurrent: currentContentId == episode.contentId,
            episodeLabels: episodeLabels,
            baseCardWidth: baseCardWidth,
            posterSize: uiCustomization.cardPresentation.posterSize,
            onSelect: { actions.onSelect($0) },
            onPlay: onPlay == nil ? nil : { actions.onPlay?($0) },
            onSetWatched: onSetWatched == nil ? nil : { await actions.onSetWatched?($0, $1) ?? .skipped },
            initialIsFavorite: favoriteStates[episode.contentId] ?? false,
            onSetFavorite: onSetFavorite == nil ? nil : { await actions.onSetFavorite?($0, $1) ?? .skipped },
            onSetWatchlist: onSetWatchlist == nil ? nil : { await actions.onSetWatchlist?($0, $1) ?? .skipped },
            initialInWatchlist: watchlistStates[episode.contentId] ?? false,
            cardHeightRatio: cardHeightRatio,
            usesAnchoredStyle: anchorsFocusedCard
        )
        .equatable()
    }

    /// Native per-card focus: the focus engine moves between episode buttons
    /// and in and out of the row, and the rail only positions the focused card
    /// at the leading slot. Entering the row lands on the anchored episode.
    private var anchoredRail: some View {
        GeometryReader { geometry in
            anchoredCards(viewportWidth: geometry.size.width)
                .onAppear {
                    seedAnchoredSelection(viewportWidth: geometry.size.width)
                }
                .task(id: SeasonScrollUpdate(request: scrollRequest, episodeIds: episodeIdentityKey)) {
                    // Resolve the current target after the new page layout mounts.
                    await Task.yield()
                    guard !Task.isCancelled,
                          scrollRequest > 0, scrollRequest != appliedScrollRequest,
                          let scrollTargetContentId,
                          let index = episodes.firstIndex(where: { $0.contentId == scrollTargetContentId })
                    else { return }
                    appliedScrollRequest = scrollRequest
                    anchoredContentId = episodes[index].contentId
                    moveAnchoredScroll(to: index, viewportWidth: geometry.size.width, timing: .season)
                }
                .onChange(of: episodeIdentityKey) { oldIds, newIds in
                    // Paging changes coordinates, not the user's selection.
                    // Preserve the visible position when seasons are prepended
                    // or evicted; appends must not restart an ongoing card slide.
                    let id = focusedCardId ?? anchoredContentId
                    let oldIndex = id.flatMap { oldIds.firstIndex(of: $0) }
                    let newIndex = id.flatMap { newIds.firstIndex(of: $0) }
                    let shift: CGFloat
                    if let oldIndex, let newIndex {
                        shift = CGFloat(newIndex - oldIndex) * (anchoredCardWidth + cardSpacing)
                    } else {
                        shift = 0
                    }
                    // Even a tail-only eviction can shrink the valid range.
                    scrollViewport.rebase(
                        by: shift,
                        maximumOffset: anchoredContentOffset(
                            for: episodes.count - 1, viewportWidth: geometry.size.width
                        )
                    )
                }
                .onChange(of: currentContentId) { _, _ in
                    // The season chip owns an explicit animated request.
                    // Its metadata update must not snap to the same target
                    // before that request gets a chance to run.
                    guard focusedCardId == nil, !isSelectingSeason else { return }
                    seedAnchoredSelection(viewportWidth: geometry.size.width)
                }
                .onChange(of: selectionRequest) { _, request in
                    guard request > 0, let selectionTargetContentId,
                          episodes.contains(where: { $0.contentId == selectionTargetContentId }) else { return }
                    if focusedCardId != nil {
                        // Moving the focused card also reports it as the active episode.
                        focusedCardId = selectionTargetContentId
                    } else {
                        seedAnchoredSelection(
                            viewportWidth: geometry.size.width,
                            targetContentId: selectionTargetContentId
                        )
                    }
                }
                .onChange(of: gaps?.pendingFoldTarget) { _, target in
                    // A run folded from its end card loses that card; focus
                    // moves back to the run's stack.
                    guard let target, let gaps else { return }
                    gaps.clearPendingFoldTarget()
                    guard let index = episodes.firstIndex(where: { $0.contentId == target }) else { return }
                    anchoredContentId = target
                    moveAnchoredScroll(to: index, viewportWidth: geometry.size.width, timing: nil)
                    // The focus engine drops a write to a card lazy layout
                    // has not mounted yet, sometimes after reporting it, so
                    // re-assert for a moment, until focus holds on the stack
                    // from one check to the next.
                    foldFocusTask?.cancel()
                    foldFocusTarget = target
                    foldFocusChecks = 0
                    foldFocusTask = Task { @MainActor in
                        for _ in 0..<10 {
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            if focusedCardId == target {
                                foldFocusChecks += 1
                                if EpisodeGapFoldFocus.isHeld(checksOnTarget: foldFocusChecks) { break }
                            } else {
                                foldFocusChecks = 0
                                focusedCardId = target
                            }
                            try? await Task.sleep(for: .milliseconds(60))
                        }
                        guard !Task.isCancelled else { return }
                        foldFocusTarget = nil
                    }
                }
                .onChange(of: focusedCardId) { oldId, contentId in
                    if let foldFocusTarget,
                       EpisodeGapFoldFocus.ends(
                           from: oldId, to: contentId, target: foldFocusTarget, checksOnTarget: foldFocusChecks,
                           isInRail: { id in episodes.contains(where: { $0.contentId == id }) }
                       ) {
                        stopFoldFocus()
                    }
                    focusTrace.railFocusChanged(contentId != nil)
                    if let contentId,
                       let index = episodes.firstIndex(where: { $0.contentId == contentId }) {
                        if let oldId, let oldIndex = episodes.firstIndex(where: { $0.contentId == oldId }) {
                            focusTrace.recordMove(index - oldIndex)
                        }
                        anchoredContentId = contentId
                        moveAnchoredScroll(to: index, viewportWidth: geometry.size.width, timing: .episode)
                        requestEpisodesNearBoundary(at: index)
                    }
                    onFocusedEpisodeChange?(contentId)
                }
        }
        .frame(height: anchoredRailHeight)
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { notification in
            guard foldFocusTarget != nil, let rail = scrollViewport.scrollView,
                  let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey]
                    as? UIFocusUpdateContext else { return }
            if EpisodeGapFoldFocus.viewerMoved(
                hasHeading: !context.focusHeading.isEmpty,
                fromRail: context.previouslyFocusedView?.isDescendant(of: rail) == true,
                toRail: context.nextFocusedView?.isDescendant(of: rail) == true
            ) {
                stopFoldFocus()
            }
        }
        .onChange(of: isSelectingSeason) { _, ownsFocus in
            if !ownsFocus {
                scrollViewport.finishScroll()
            }
        }
        .onDisappear {
            stopFoldFocus()
            scrollViewport.stopScroll()
            scrollViewport.scrollView = nil
            focusTrace.stop()
            onFocusedEpisodeChange?(nil)
        }
    }

    private func stopFoldFocus() {
        foldFocusTask?.cancel()
        foldFocusTarget = nil
    }

    /// The pinned card sits at the leading slot, so its predecessor is off
    /// screen. A lazy stack only keeps cards inside its scroll view's bounds,
    /// and focus can only reach loaded cards, so the scroll view extends one
    /// card step past the visible leading edge. A mask keeps the visible crop.
    private var anchoredLookbehind: CGFloat {
        anchoredCardWidth + cardSpacing
    }

    private func anchoredCards(viewportWidth: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: cardSpacing) {
                // Resolve the active profile once for the rail. The store is
                // observable, so a new answer also updates mounted cards.
                let spoilers = EpisodeSpoilerPreferences.shared.settings
                ForEach(episodes) { episode in
                    episodeCard(episode, spoilers: spoilers)
                        .focused($focusedCardId, equals: episode.contentId)
                        .zIndex(focusedCardId == episode.contentId ? 1 : 0)
                }
            }
            .background {
                TVDetailScrollViewResolver { scrollViewport.attach($0) }
            }
            // Preserve the existing crop, hover clearance and trailing boundary.
            .padding(
                .leading,
                anchoredLookbehind + EpisodeHomeHoverMetrics.leadingInset(for: anchoredCardWidth)
            )
            .padding(
                .trailing,
                anchoredTrailingInset(viewportWidth: viewportWidth)
            )
            .padding(.vertical, 12)
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x
        } action: { _, _ in
            scrollViewport.reconcileOffset()
        }
        .scrollClipDisabled()
        .frame(width: viewportWidth + anchoredLookbehind, height: anchoredRailHeight)
        .padding(.leading, -anchoredLookbehind)
        .frame(
            width: viewportWidth,
            height: anchoredRailHeight,
            alignment: .topLeading
        )
        .mask(Rectangle())
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { focusTrace.railFrame = $0 }
        .focusSection()
        .defaultFocus($focusedCardId, anchoredContentId ?? currentContentId, priority: .userInitiated)
        .focusScope(anchoredFocusScope)
    }

    private var anchoredCardWidth: CGFloat {
        baseCardWidth * uiCustomization.cardPresentation.posterSize.scale
    }

    private var anchoredRailHeight: CGFloat {
        Self.anchoredHeight(cardWidth: anchoredCardWidth, cardHeightRatio: cardHeightRatio)
    }

    /// Height of the anchored rail: still, caption, and vertical padding.
    /// Series reserves the same height while a season loads.
    static func anchoredHeight(cardWidth: CGFloat, cardHeightRatio: CGFloat) -> CGFloat {
        cardWidth * cardHeightRatio + TVEpisodeCardCaptionMetrics.anchoredHeight + 24
    }

    private var episodeIdentityKey: [String] {
        episodes.map(\.contentId)
    }

    private func anchoredContentOffset(
        for index: Int,
        viewportWidth: CGFloat
    ) -> CGFloat {
        guard !episodes.isEmpty else { return 0 }
        let step = anchoredCardWidth + cardSpacing
        let contentWidth = CGFloat(episodes.count) * anchoredCardWidth
            + CGFloat(max(episodes.count - 1, 0)) * cardSpacing
        let minimumTrailingOffset = max(0, contentWidth - viewportWidth)
        // Keep the hard rail crop, but stop its terminal position on the next
        // complete card step. The final group can then show a full card at
        // both edges while the last episode remains entirely visible; any
        // remainder becomes harmless trailing breathing room.
        let maximumOffset = ceil(minimumTrailingOffset / step) * step
        return min(CGFloat(index) * step, maximumOffset)
    }

    /// Adds only the extra scrollable width needed to preserve the rail's
    /// existing stepped trailing boundary. SwiftUI can then clamp concrete
    /// scroll positions natively without changing the final card grouping.
    private func anchoredTrailingInset(viewportWidth: CGFloat) -> CGFloat {
        guard !episodes.isEmpty else { return 0 }
        let leadingInset = EpisodeHomeHoverMetrics.leadingInset(for: anchoredCardWidth)
        let contentWidth = CGFloat(episodes.count) * anchoredCardWidth
            + CGFloat(max(episodes.count - 1, 0)) * cardSpacing
        let naturalMaximumOffset = max(
            0,
            leadingInset + contentWidth - viewportWidth
        )
        let desiredMaximumOffset = anchoredContentOffset(
            for: episodes.count - 1,
            viewportWidth: viewportWidth
        )
        return max(0, desiredMaximumOffset - naturalMaximumOffset)
    }

    private func seedAnchoredSelection(
        viewportWidth: CGFloat,
        targetContentId: String? = nil
    ) {
        let target = targetContentId ?? focusedCardId ?? currentContentId
        let episode = episodes.first(where: { $0.contentId == target })
            ?? episodes.first(where: { $0.contentId == anchoredContentId })
            ?? episodes.first
        guard let episode,
              let index = episodes.firstIndex(where: { $0.contentId == episode.contentId }) else { return }
        anchoredContentId = episode.contentId
        moveAnchoredScroll(to: index, viewportWidth: viewportWidth, timing: nil)
    }

    /// Focus can only reach loaded cards, so ask for the neighbouring season
    /// as soon as focus lands on either end of the loaded window.
    private func requestEpisodesNearBoundary(at index: Int) {
        if index == 0 { onRequestPrevious?() }
        if index == episodes.count - 1 { onRequestNext?() }
    }

    /// `timing` nil (or Reduce Motion) jumps without animating.
    private func moveAnchoredScroll(
        to index: Int,
        viewportWidth: CGFloat,
        timing: SeriesSeasonScroll.Timing?
    ) {
        // Pass the card's own position; the viewport clamps it to the row's
        // current end and returns to it when more pages load.
        scrollViewport.move(
            to: CGFloat(index) * (anchoredCardWidth + cardSpacing),
            maximumOffset: anchoredContentOffset(for: episodes.count - 1, viewportWidth: viewportWidth),
            timing: reduceMotion ? nil : timing
        )
    }
}

/// The anchored card draws its own Home-style lift in `EpisodeCardLabel`.
private struct TVAnchoredEpisodeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.96 : 1)
            .focusEffectDisabled()
            .animation(
                .easeOut(duration: SiloTheme.fastDuration),
                value: configuration.isPressed
            )
    }
}

private extension View {
    @ViewBuilder
    func applyEpisodeButtonStyle(anchored: Bool) -> some View {
        if anchored {
            buttonStyle(TVAnchoredEpisodeButtonStyle())
        } else {
            buttonStyle(TVCardFocusButtonStyle())
        }
    }

    /// Home's artwork-only lift for the anchored episode buttons. Plain
    /// rails use `TVCardFocusButtonStyle`.
    @ViewBuilder
    func episodeHomeHoverEffect(
        enabled: Bool,
        isFocused: Bool,
        cornerRadius: CGFloat,
        reduceMotion: Bool
    ) -> some View {
        if enabled {
            self
                .tvCardLift(isFocused: isFocused, cornerRadius: cornerRadius)
                .animation(
                    reduceMotion ? nil : .smooth(duration: 0.30, extraBounce: 0),
                    value: isFocused
                )
        } else {
            self
        }
    }
}

struct TVEpisodeCard: View, Equatable {
    @Environment(\.locale) private var locale
    let episode: EpisodeListItem
    let spoilers: EpisodeSpoilerSettings
    var isCurrent: Bool = false
    /// The series' episode labels; "air_date" names episodes by date.
    var episodeLabels: String? = nil
    var baseCardWidth: CGFloat = 480
    var posterSize: CardPosterSize = .standard
    let onSelect: (String) -> Void
    var onPlay: ((String) -> Void)? = nil
    var onSetWatched: ((_ contentId: String, _ played: Bool) async -> PersonalStateOutcome)? = nil
    var initialIsFavorite = false
    var onSetFavorite: ((_ contentId: String, _ isFavorite: Bool) async -> PersonalStateOutcome)? = nil
    var onSetWatchlist: ((_ contentId: String, _ inWatchlist: Bool) async -> PersonalStateOutcome)? = nil

    var initialInWatchlist = false
    var cardHeightRatio: CGFloat = 9 / 16
    /// The Series carousel's look: compact caption and Home's artwork-only
    /// lift.
    var usesAnchoredStyle = false

    @State private var actionFeedback = MediaActionFeedback()
    @State private var playedOverride: Bool?
    @State private var favoriteOverride: Bool?
    @State private var watchlistOverride: Bool?

    private var cardWidth: CGFloat { baseCardWidth * posterSize.scale }
    private var stillHeight: CGFloat { cardWidth * cardHeightRatio }
    private let stillCornerRadius: CGFloat = 18

    /// By what the card shows and which actions it offers. `TVEpisodeRail`
    /// keeps the actions themselves up to date.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.episode == rhs.episode && lhs.spoilers == rhs.spoilers && lhs.isCurrent == rhs.isCurrent
            && lhs.episodeLabels == rhs.episodeLabels && lhs.baseCardWidth == rhs.baseCardWidth
            && lhs.posterSize == rhs.posterSize && lhs.cardHeightRatio == rhs.cardHeightRatio
            && lhs.usesAnchoredStyle == rhs.usesAnchoredStyle
            && lhs.initialIsFavorite == rhs.initialIsFavorite && lhs.initialInWatchlist == rhs.initialInWatchlist
            && (lhs.onPlay == nil) == (rhs.onPlay == nil) && (lhs.onSetWatched == nil) == (rhs.onSetWatched == nil)
            && (lhs.onSetFavorite == nil) == (rhs.onSetFavorite == nil)
            && (lhs.onSetWatchlist == nil) == (rhs.onSetWatchlist == nil)
    }

    var body: some View {
        let metadata = EpisodeRailMetadata(episode, locale: locale)
        let button = Button {
            onSelect(episode.contentId)
        } label: {
            EpisodeCardLabel(
                episode: episode,
                isPlayed: isPlayed,
                hidesStill: spoilers.hidesImage(
                    for: EpisodeWatchState(episode.userData, playedOverride: playedOverride), isEpisodeStill: episode.stillIsEpisodeStill
                ),
                isCurrent: isCurrent,
                episodeLabels: episodeLabels,
                metadata: metadata,
                cardWidth: cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: stillCornerRadius,
                usesAnchoredStyle: usesAnchoredStyle
            )
        }
        .applyEpisodeButtonStyle(anchored: usesAnchoredStyle)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(episodeRailAccessibilityLabel(
            for: episode,
            isCurrent: isCurrent,
            isPlayed: isPlayed,
            episodeLabels: episodeLabels,
            metadata: metadata,
            locale: locale
        ))

        button.tvCardMenu(menuActions)
        .onPlayPauseCommand {
            onPlay?(episode.contentId)
        }
        .mediaActionFeedback(actionFeedback)
        .onChange(of: episode.userData?.played) { _, refreshedValue in
            guard let playedOverride, refreshedValue == playedOverride else { return }
            self.playedOverride = nil
        }
        .onChange(of: initialIsFavorite) { _, refreshedValue in
            guard let favoriteOverride, refreshedValue == favoriteOverride else { return }
            self.favoriteOverride = nil
        }
        .onChange(of: initialInWatchlist) { _, refreshedValue in
            guard let watchlistOverride, refreshedValue == watchlistOverride else { return }
            self.watchlistOverride = nil
        }
    }

    private var inWatchlist: Bool {
        watchlistOverride ?? initialInWatchlist
    }

    private var isPlayed: Bool {
        playedOverride ?? episode.userData?.played ?? false
    }

    private var isFavorite: Bool {
        favoriteOverride ?? initialIsFavorite
    }

    /// Watched first, then the personal lists, as in the detail More menu.
    /// `actionFeedback` ignores a change while another is being saved.
    private func menuActions() -> [TVCardMenuAction] {
        var actions: [TVCardMenuAction] = []
        if EpisodeSpoilerPreferences.shared.awaitingAnswer {
            actions.append(TVCardMenuAction(
                title: AppLanguage.string(.commonRetry, locale: locale), systemImage: "arrow.clockwise"
            ) {
                Task { await EpisodeSpoilerPreferences.shared.refresh() }
            })
        }
        if let onSetWatched {
            actions.append(toggle(
                isPlayed ? .detailMoreMarkEpisodeUnwatched : .detailMoreMarkEpisodeWatched,
                systemImage: isPlayed ? "checkmark.circle.fill" : "checkmark.circle",
                $playedOverride, to: !isPlayed, write: onSetWatched
            ))
        }
        if let onSetFavorite {
            actions.append(toggle(
                isFavorite ? .detailMoreRemoveFavorite : .detailMoreAddFavorite,
                systemImage: isFavorite ? "heart.fill" : "heart",
                $favoriteOverride, to: !isFavorite, write: onSetFavorite
            ))
        }
        if let onSetWatchlist {
            actions.append(toggle(
                inWatchlist ? .detailWatchlistRemove : .detailWatchlistAdd,
                systemImage: inWatchlist ? "bookmark.fill" : "bookmark",
                $watchlistOverride, to: !inWatchlist, write: onSetWatchlist
            ))
        }
        return actions
    }

    /// Shows `value` at once and restores what the card showed before when
    /// the server doesn't take it.
    private func toggle(
        _ title: LocalizedStringResource,
        systemImage: String,
        _ shown: Binding<Bool?>,
        to value: Bool,
        write: @escaping (_ contentId: String, _ value: Bool) async -> PersonalStateOutcome
    ) -> TVCardMenuAction {
        TVCardMenuAction(title: AppLanguage.string(title, locale: locale), systemImage: systemImage) {
            let previous = shown.wrappedValue
            actionFeedback.perform {
                shown.wrappedValue = value
                let outcome = await write(episode.contentId, value)
                if outcome != .applied { shown.wrappedValue = previous }
                return outcome
            }
        }
    }
}

private struct EpisodeCardLabel: View {
    @Environment(\.locale) private var locale
    let episode: EpisodeListItem
    let isPlayed: Bool
    /// Spoiler protection: blur the still of an episode the profile has not
    /// started.
    var hidesStill = false
    let isCurrent: Bool
    let episodeLabels: String?
    let metadata: EpisodeRailMetadata
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    /// The Series carousel's look: compact caption and Home's artwork-only
    /// lift.
    let usesAnchoredStyle: Bool

    @Environment(\.isFocused) private var hasFocus
    @Environment(\.isTVMenuOpen) private var isMenuOpen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap) {
            still
            // The iPhone card's caption without its description: the focused
            // episode's synopsis is already in the hero above the rail.
            VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.lineSpacing) {
                captionLine(
                    EpisodeCardCaption.railTitle(for: episode, episodeLabels: episodeLabels, locale: locale),
                    font: .system(size: usesAnchoredStyle ? 20 : 24, weight: .semibold),
                    height: usesAnchoredStyle
                        ? TVEpisodeCardCaptionMetrics.anchoredTitleHeight
                        : TVEpisodeCardCaptionMetrics.titleHeight
                )
                .tvCardTitleFocus(isFocused: isHighlighted)
                let metadataFont = Font.system(size: usesAnchoredStyle ? 17 : 18, weight: .medium)
                if let rangeCount = metadata.rangeCount {
                    // A multi-episode video: "2 episodes" leads the line.
                    HStack(spacing: 10) {
                        EpisodeRangeTag(text: rangeCount, font: metadataFont, color: nil)
                        if let metadata = metadata.dateAndRuntime {
                            Text(metadata)
                                .font(metadataFont)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(width: cardWidth, height: TVEpisodeCardCaptionMetrics.metadataHeight, alignment: .topLeading)
                    .clipped()
                    // Still in the carousel, like `captionLine`.
                    .transaction { transaction in
                        guard usesAnchoredStyle else { return }
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                    .tvCardSubtitleFocus(isFocused: isHighlighted)
                } else if let metadata = metadata.dateAndRuntime {
                    captionLine(
                        metadata,
                        font: metadataFont,
                        height: TVEpisodeCardCaptionMetrics.metadataHeight
                    )
                    .tvCardSubtitleFocus(isFocused: isHighlighted)
                }
            }
            .tvCardCaptionFocus(
                isFocused: isHighlighted,
                posterOverhang: captionOverhang,
                spacing: TVEpisodeCardCaptionMetrics.gap
            )
        }
        .frame(width: cardWidth, alignment: .leading)
    }

    private func captionLine(_ text: String, font: Font, height: CGFloat) -> some View {
        Text(text)
            .font(font)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: cardWidth, height: height, alignment: .topLeading)
            .clipped()
            // The Series carousel keeps its caption inside the moving control
            // without animating that layout independently.
            .transaction { transaction in
                guard usesAnchoredStyle else { return }
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
    }

    /// The focused card, or the episode Play acts on while focus is
    /// elsewhere, gets the outline and the bright caption.
    private var isFocused: Bool { hasFocus || isMenuOpen }
    private var isHighlighted: Bool { isFocused || isCurrent }

    /// How far the lifted still extends below its frame. Only the anchored
    /// style lifts the still alone; the plain style lifts the whole card.
    private var captionOverhang: CGFloat {
        usesAnchoredStyle ? TVCardOutlineButtonStyle.focusedOverhang(forHeight: stillHeight) : 0
    }

    private var still: some View {
        ZStack(alignment: .bottom) {
            Color.siloSurfaceElevated
                .frame(width: cardWidth, height: stillHeight)

            AsyncImageView(
                url: episode.stillUrl ?? "",
                thumbhash: episode.stillThumbhash,
                targetSize: CGSize(width: cardWidth, height: stillHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.television
            )
            .frame(width: cardWidth, height: stillHeight)
            .episodeSpoilerBlur(hidesStill)

            if isPlayed {
                Color.black.opacity(0.35)
                    .frame(width: cardWidth, height: stillHeight)
                    .overlay(alignment: .topTrailing) {
                        CardWatchStatus(
                            played: true,
                            episodesLeft: nil,
                            metrics: WatchStatusMetrics(
                                artwork: CGSize(width: cardWidth, height: stillHeight),
                                variant: .wide,
                                dynamicTypeSize: dynamicTypeSize
                            )
                        )
                    }
                    .environment(\.layoutDirection, .leftToRight)
            }

            if let progress = progressFraction {
                ProgressBar(value: progress)
            }
        }
        .frame(width: cardWidth, height: stillHeight)
        .clipShape(RoundedRectangle(cornerRadius: stillCornerRadius))
        // Also outline the episode the Play button acts on while focus is
        // elsewhere, such as on Play itself after opening it from Up Next.
        .tvFocusRing(
            isFocused: isHighlighted,
            cornerRadius: stillCornerRadius
        )
        // Home lifts only the artwork button, not its caption. Doing the same
        // here keeps caption geometry and carousel offsets perfectly stable.
        // Match the rail's 0.30-second smooth curve so the hover transfers at
        // exactly the same rate as the episode slide instead of snapping early.
        .episodeHomeHoverEffect(
            enabled: usesAnchoredStyle,
            isFocused: isFocused,
            cornerRadius: stillCornerRadius,
            reduceMotion: reduceMotion
        )
    }

    private var progressFraction: Double? {
        guard let userData = episode.userData,
              let pos = userData.positionSeconds,
              let dur = userData.durationSeconds,
              dur > 0, pos > 0, pos < dur
        else { return nil }
        return pos / dur
    }
}

/// Caption geometry under an episode card's still: the title line, then the
/// air date and runtime. The anchored rail reserves these heights.
enum TVEpisodeCardCaptionMetrics {
    static let gap: CGFloat = 18
    static let anchoredTitleHeight: CGFloat = 28
    static let titleHeight: CGFloat = 32
    static let lineSpacing: CGFloat = 4
    static let metadataHeight: CGFloat = 24

    /// Still-to-caption gap plus the Series carousel's two caption lines.
    static var anchoredHeight: CGFloat { gap + anchoredTitleHeight + lineSpacing + metadataHeight }
    /// The same for the larger plain cards (Watch Party's episode picker).
    static var plainHeight: CGFloat { gap + titleHeight + lineSpacing + metadataHeight }
}

/// Reserves the anchored rail's card geometry while a season loads so lower
/// sections don't jump when real episodes arrive.
struct TVEpisodeRailPlaceholder: View {
    let cardWidth: CGFloat
    let cardHeightRatio: CGFloat
    let cardSpacing: CGFloat
    private var stillHeight: CGFloat { cardWidth * cardHeightRatio }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: cardSpacing) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: TVEpisodeCardCaptionMetrics.gap) {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(Color.siloSurfaceElevated)
                            .frame(width: cardWidth, height: stillHeight)
                        VStack(alignment: .leading, spacing: 13) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.22))
                                .frame(width: 112, height: 15)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.16))
                                .frame(width: 84, height: 13)
                        }
                    }
                    .frame(width: cardWidth, alignment: .leading)
                }
            }
            .padding(.vertical, 12)
        }
        .allowsHitTesting(false)
        .focusable(false)
        .accessibilityHidden(true)
    }
}

#endif
