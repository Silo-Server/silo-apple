#if !os(tvOS)
import SwiftUI

/// Episode cards in the Series page's selected season. Selection and playback
/// are supplied by the Series page so browsing never pushes another detail.
struct PhoneEpisodeRail: View {
    let episodes: [EpisodeListItem]
    let onSelect: (String) -> Void
    var onPlay: ((String) -> Void)? = nil
    var currentContentId: String? = nil
    /// The series' episode labels; "air_date" names episodes by date.
    var episodeLabels: String? = nil
    var selectsCenteredEpisode = false
    var onSetWatched: ((EpisodeListItem, Bool) -> Void)? = nil
    var isUpdatingWatched = false
    var favoriteStates: [String: Bool] = [:]
    var watchlistStates: [String: Bool] = [:]
    var onSetFavorite: ((String, Bool) async -> PersonalStateOutcome)? = nil
    var onSetWatchlist: ((String, Bool) async -> PersonalStateOutcome)? = nil
    /// Asks for an episode's favorite and watchlist state, as its menu opens.
    var onOpenMenu: ((String) -> Void)? = nil
    /// Upcoming and missing episodes merged into `episodes`, by id.
    var gapEntries: [String: EpisodeGapEntry] = [:]
    var gaps: EpisodeGapsStore? = nil

    private var uiCustomization: UICustomizationPreferences { .shared }
    @State private var visibleEpisodeId: String?
    @State private var railWidth: CGFloat = 0
    /// Set while a fold from a run's end card returns the rail to the run's
    /// stack (see `fold`).
    @State private var foldReturn: (id: String, task: Task<Void, Never>)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.detailIsPadVideo) private var isPadVideo

    private var cardWidth: CGFloat {
        240 * uiCustomization.cardPresentation.posterSize.scale
    }
    private var stillHeight: CGFloat { cardWidth * 9 / 16 }
    private let cardSpacing: CGFloat = 14
    private let stillCornerRadius: CGFloat = 8

    var body: some View {
        // A lazy row measures only the cards it has built, so every card
        // keeps room for a multi-episode video's tabs when one has them.
        let reservesPartTabs = episodes.contains { $0.showsPartTabs }
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: cardSpacing) {
                ForEach(episodes) { episode in
                    if let gaps, let entry = gapEntries[episode.contentId] {
                        VStack(spacing: 4) {
                            gapCard(entry, id: episode.contentId, store: gaps)
                            if reservesPartTabs, !dynamicTypeSize.isAccessibilitySize, !entry.isFold {
                                PhoneEpisodeCard.partTabsPlaceholder(isCurrent: false)
                                    .frame(width: cardWidth)
                            }
                        }
                        .id(episode.contentId)
                    } else {
                        episodeCard(episode, reservesPartTabs: reservesPartTabs)
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, alignsLeading ? 0 : SiloTheme.safePadding)
            .padding(.vertical, 4)
            .phoneMediaRailBounds()
            .mouseDragScrolling()
        }
        .contentMargins(.leading, leadingContentMargin, for: .scrollContent)
        .contentMargins(.trailing, trailingContentMargin, for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard abs(width - railWidth) >= 0.5 else { return }
            railWidth = width
        }
        .scrollTargetBehavior(targetBehavior)
        .scrollPosition(id: $visibleEpisodeId, anchor: alignsLeading ? .leading : .center)
        .onAppear {
            visibleEpisodeId = currentContentId ?? episodes.first?.contentId
        }
        .onChange(of: episodes.map(\.contentId)) { _, newIds in
            guard case .replace(let target) = PhoneEpisodeRailLayout.replacement(
                in: newIds, visible: visibleEpisodeId, current: currentContentId, foldingTo: foldReturn?.id
            ) else { return }
            cancelFoldReturn()
            visibleEpisodeId = target
        }
        .onDisappear(perform: cancelFoldReturn)
        .onChange(of: currentContentId) { _, newId in
            guard let newId, visibleEpisodeId != newId else { return }
            if reduceMotion {
                visibleEpisodeId = newId
            } else {
                withAnimation(.snappy(duration: 0.28, extraBounce: 0)) {
                    visibleEpisodeId = newId
                }
            }
        }
        .onScrollPhaseChange { _, newPhase in
            // A new drag takes over from the return animation. Let its
            // eventual idle phase select the episode the viewer chose.
            if newPhase == .interacting { cancelFoldReturn() }
            guard selectsCenteredEpisode, foldReturn == nil,
                  newPhase == .idle,
                  let visibleEpisodeId,
                  visibleEpisodeId != currentContentId,
                  // A gap card has nothing to select.
                  gapEntries[visibleEpisodeId] == nil else { return }
            // Native scroll settling has already animated the card into place.
            // A second enclosing animation makes every dependent view animate
            // its layout and is the source of the apparent vertical judder.
            onSelect(visibleEpisodeId)
        }
    }

    private func episodeCard(_ episode: EpisodeListItem, reservesPartTabs: Bool) -> some View {
        PhoneEpisodeCard(
            episode: episode,
            reservesPartTabs: reservesPartTabs,
            isCurrent: currentContentId == episode.contentId,
            episodeLabels: episodeLabels,
            cardWidth: cardWidth,
            stillHeight: stillHeight,
            stillCornerRadius: stillCornerRadius,
            onSelect: { onSelect(episode.contentId) },
            onPlay: onPlay.map { play in
                { play(episode.contentId) }
            },
            onSetWatched: onSetWatched,
            isUpdatingWatched: isUpdatingWatched,
            isFavorite: favoriteStates[episode.contentId] ?? false,
            inWatchlist: watchlistStates[episode.contentId] ?? false,
            onSetFavorite: onSetFavorite,
            onSetWatchlist: onSetWatchlist,
            onOpenMenu: onOpenMenu
        )
        .id(episode.contentId)
    }
}

extension PhoneEpisodeRail {
    @ViewBuilder
    private func gapCard(_ entry: EpisodeGapEntry, id: String, store: EpisodeGapsStore) -> some View {
        switch entry {
        case .gap(let gap):
            PhoneEpisodeGapCard(
                gap: gap,
                store: store,
                episodeLabels: episodeLabels,
                cardWidth: cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: stillCornerRadius
            )
        case .stack(let stack):
            PhoneEpisodeGapStackCard(
                stack: stack,
                store: store,
                cardWidth: cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: stillCornerRadius
            )
        case .fold(let stack):
            PhoneEpisodeGapFoldCard(
                stack: stack,
                stillHeight: stillHeight,
                stillCornerRadius: stillCornerRadius,
                onFold: { fold(stack, from: id, store: store) }
            )
        }
    }

    private func cancelFoldReturn() {
        foldReturn?.task.cancel()
        foldReturn = nil
    }

    /// Folds an unfolded run. From the run's end card, whose slot goes
    /// away, the rail first returns to the run's own slot (its first Fold
    /// card, which becomes the stack), then folds. Folding first and
    /// scrolling after raced the collapse: the rail could settle with the
    /// stack partly off screen, or select the next episode.
    private func fold(_ stack: EpisodeGapStack, from cardId: String, store: EpisodeGapsStore) {
        let animation: Animation? = reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0)
        guard cardId != stack.id else {
            // A delayed fold must not close this run if the viewer reopens it.
            if foldReturn?.id == stack.id { cancelFoldReturn() }
            withAnimation(animation) { store.toggleRun(stack.id, from: stack.id) }
            return
        }
        // A second tap while the rail moves back to the run is ignored.
        guard foldReturn == nil else { return }
        withAnimation(animation) {
            visibleEpisodeId = stack.id
        }
        // A `scrollPosition` change never reports an animation completion,
        // so wait out the 0.28 s return scroll instead of waiting for one.
        let task = Task { @MainActor in
            if animation != nil {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled else { return }
            withAnimation(animation) { store.foldRun(stack.id) }
            // Past the collapse, so its settling selects nothing.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            foldReturn = nil
        }
        foldReturn = (stack.id, task)
    }

    /// Match the Duo's selection anchor and end padding so a swipe can
    /// select the last episode even on a full-width iPad rail.
    private var alignsLeading: Bool { isPadVideo || HorizontalMediaRailLayout.isPhone }

    private var targetBehavior: ViewAlignedScrollTargetBehavior {
        #if os(iOS)
        if #available(iOS 26, *), isPadVideo {
            return .viewAligned(limitBehavior: .never, anchor: .leading)
        }
        #endif
        return HorizontalMediaRailLayout.targetBehavior
    }

    private var leadingContentMargin: CGFloat {
        alignsLeading ? SiloTheme.safePadding : 0
    }

    private var trailingContentMargin: CGFloat {
        guard alignsLeading else { return 0 }
        guard selectsCenteredEpisode else { return leadingContentMargin }
        return PhoneEpisodeRailLayout.selectingTrailingMargin(
            railWidth: railWidth,
            leadingMargin: leadingContentMargin,
            cardWidth: cardWidth
        )
    }
}

extension EnvironmentValues {
    /// Only the page owns the vertical scroll view containing an episode grid or list.
    @Entry var scrollToEpisodeStack: (String) -> Void = { _ in }
}

/// A grid under a centred detail column, or a list on the folded Duo.
/// Uses the same cards, actions and menus as the horizontal rail, upcoming
/// and missing episodes included.
struct PhoneEpisodeStack: View {
    enum Style: Equatable {
        case grid
        case list
    }

    let style: Style
    let episodes: [EpisodeListItem]
    let onSelect: (String) -> Void
    var onPlay: ((String) -> Void)? = nil
    var currentContentId: String? = nil
    var episodeLabels: String? = nil
    var onSetWatched: ((EpisodeListItem, Bool) -> Void)? = nil
    var isUpdatingWatched = false
    var favoriteStates: [String: Bool] = [:]
    var watchlistStates: [String: Bool] = [:]
    var onSetFavorite: ((String, Bool) async -> PersonalStateOutcome)? = nil
    var onSetWatchlist: ((String, Bool) async -> PersonalStateOutcome)? = nil
    /// Asks for an episode's favorite and watchlist state, as its menu opens.
    var onOpenMenu: ((String) -> Void)? = nil
    /// Upcoming and missing episodes merged into `episodes`, by id.
    var gapEntries: [String: EpisodeGapEntry] = [:]
    var gaps: EpisodeGapsStore? = nil

    @Environment(\.scrollToEpisodeStack) private var scrollToEpisodeStack
    @Environment(\.detailPageWidthHint) private var pageWidthHint
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.detailIsPadVideo) private var isPadVideo
    @State private var width: CGFloat = 0
    /// Set while a fold from a run's end card returns the page to the run's
    /// stack (see `fold`).
    @State private var foldReturn: (id: String, task: Task<Void, Never>)?

    var body: some View {
        let layout = PhoneEpisodeStackLayout(
            style: style,
            width: width > 0 ? width : pageWidthHint,
            isPadVideo: isPadVideo
        )
        Group {
            switch style {
            case .grid:
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.fixed(layout.cardWidth), spacing: layout.spacing, alignment: .top),
                        count: layout.columns
                    ),
                    alignment: .leading,
                    spacing: 20
                ) {
                    cards(layout: layout)
                }
            case .list:
                LazyVStack(alignment: .leading, spacing: 14) {
                    cards(layout: layout)
                }
            }
        }
        .padding(.horizontal, SiloTheme.safePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard abs(newWidth - width) >= 0.5 else { return }
            width = newWidth
        }
        .onChange(of: episodes.map(\.contentId)) { _, ids in
            guard let id = foldReturn?.id, !ids.contains(id) else { return }
            cancelFoldReturn()
        }
        .onDisappear(perform: cancelFoldReturn)
    }

    private func cancelFoldReturn() {
        foldReturn?.task.cancel()
        foldReturn = nil
    }

    private func cards(layout: PhoneEpisodeStackLayout) -> some View {
        ForEach(episodes) { episode in
            if let gaps, let entry = gapEntries[episode.contentId] {
                gapCard(entry, id: episode.contentId, layout: layout, store: gaps)
                    .id(episode.contentId)
            } else {
                episodeCard(episode, layout: layout)
            }
        }
    }

    private func episodeCard(_ episode: EpisodeListItem, layout: PhoneEpisodeStackLayout) -> some View {
        PhoneEpisodeCard(
            episode: episode,
            reservesPartTabs: false,
            isCurrent: currentContentId == episode.contentId,
            episodeLabels: episodeLabels,
            cardWidth: layout.cardWidth,
            stillHeight: layout.cardWidth * 9 / 16,
            stillCornerRadius: 8,
            onSelect: { onSelect(episode.contentId) },
            onPlay: onPlay.map { play in
                { play(episode.contentId) }
            },
            onSetWatched: onSetWatched,
            isUpdatingWatched: isUpdatingWatched,
            isFavorite: favoriteStates[episode.contentId] ?? false,
            inWatchlist: watchlistStates[episode.contentId] ?? false,
            onSetFavorite: onSetFavorite,
            onSetWatchlist: onSetWatchlist,
            onOpenMenu: onOpenMenu,
            isRow: style == .list
        )
        .id(episode.contentId)
    }

    @ViewBuilder
    private func gapCard(
        _ entry: EpisodeGapEntry, id: String, layout: PhoneEpisodeStackLayout, store: EpisodeGapsStore
    ) -> some View {
        let stillHeight = layout.cardWidth * 9 / 16
        switch entry {
        case .gap(let gap):
            PhoneEpisodeGapCard(
                gap: gap,
                store: store,
                episodeLabels: episodeLabels,
                cardWidth: layout.cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: 8,
                isRow: style == .list
            )
        case .stack(let stack):
            PhoneEpisodeGapStackCard(
                stack: stack,
                store: store,
                cardWidth: layout.cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: 8,
                isRow: style == .list
            )
        case .fold(let stack):
            PhoneEpisodeGapFoldCard(
                stack: stack,
                cardWidth: layout.cardWidth,
                stillHeight: stillHeight,
                stillCornerRadius: 8,
                onFold: { fold(stack, from: id, store: store) }
            )
        }
    }

    /// Folds an unfolded run. From the run's end card, far down the page
    /// in a long run, the page first scrolls back up to the run's first
    /// Fold card (which becomes the stack), then folds, so the viewer stays
    /// on the run rather than past it.
    private func fold(
        _ stack: EpisodeGapStack, from cardId: String, store: EpisodeGapsStore
    ) {
        let animation: Animation? = reduceMotion ? nil : .snappy(duration: 0.25)
        guard cardId != stack.id else {
            // A delayed fold must not close this run if the viewer reopens it.
            if foldReturn?.id == stack.id { cancelFoldReturn() }
            withAnimation(animation) { store.foldRun(stack.id) }
            return
        }
        // A second tap while the page moves back to the run is ignored.
        guard foldReturn == nil else { return }
        withAnimation(animation) { scrollToEpisodeStack(stack.id) }
        let task = Task { @MainActor in
            if animation != nil {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled else { return }
            withAnimation(animation) { store.foldRun(stack.id) }
            foldReturn = nil
        }
        foldReturn = (stack.id, task)
    }
}

/// Card sizes for `PhoneEpisodeStack` in a container `width` points wide,
/// its side padding included.
struct PhoneEpisodeStackLayout: Equatable {
    let columns: Int
    let cardWidth: CGFloat
    let spacing: CGFloat

    /// A list row's still: wide enough to recognise the scene, narrow
    /// enough to leave the text beside it most of the row.
    static let rowStillWidth: CGFloat = 128

    init(style: PhoneEpisodeStack.Style, width: CGFloat, isPadVideo: Bool = false) {
        switch style {
        case .grid:
            spacing = 16
            let content = max(width - 2 * SiloTheme.safePadding, 0)
            // Keep iPad cards close to the 240pt stills requested for episodes.
            let fit = (content + spacing) / (240 + spacing)
            columns = isPadVideo ? max(2, Int(fit.rounded())) : 2
            let gaps = CGFloat(columns - 1) * spacing
            cardWidth = max(((content - gaps) / CGFloat(columns)).rounded(.down), 120)
        case .list:
            columns = 1
            spacing = 14
            cardWidth = Self.rowStillWidth
        }
    }
}

/// Scroll geometry for the phone episode rail.
enum PhoneEpisodeRailLayout {
    enum Replacement: Equatable {
        case keep
        case replace(String?)
    }

    /// The stack keeps its ID through a fold even when the visible end
    /// card disappears. An empty rail loses the stack and must cancel
    /// the fold even though it has no new scroll target.
    static func replacement(
        in ids: [String], visible: String?, current: String?, foldingTo: String?
    ) -> Replacement {
        if let anchor = foldingTo ?? visible, ids.contains(anchor) { return .keep }
        if let current, ids.contains(current) { return .replace(current) }
        return .replace(ids.first)
    }

    /// Trailing margin that lets the last card snap to the leading edge.
    ///
    /// The phone rail snaps cards to its leading edge, and a rail that
    /// selects the snapped episode selects the card there. With only the
    /// leading margin at the end, the content runs out before the last card
    /// reaches that edge: the rail stops with the previous card still in the
    /// leading slot, so swiping can never select the last episode. Extending
    /// the trailing margin to the rest of the rail's width fixes that. It
    /// never drops below the leading margin, and stays there until the rail
    /// has been measured.
    static func selectingTrailingMargin(
        railWidth: CGFloat,
        leadingMargin: CGFloat,
        cardWidth: CGFloat
    ) -> CGFloat {
        max(leadingMargin, railWidth - leadingMargin - cardWidth)
    }
}

struct PhoneEpisodeCard: View {
    #if os(iOS)
    @Environment(\.metadataSeries) private var metadataSeries
    @Environment(\.browseLibraryId) private var metadataLibrary
    #endif
    @Environment(\.locale) private var locale
    let episode: EpisodeListItem
    /// Another card in the row shows episode tabs; keep the same height.
    let reservesPartTabs: Bool
    let isCurrent: Bool
    let episodeLabels: String?
    let cardWidth: CGFloat
    let stillHeight: CGFloat
    let stillCornerRadius: CGFloat
    let onSelect: () -> Void
    let onPlay: (() -> Void)?
    let onSetWatched: ((EpisodeListItem, Bool) -> Void)?
    let isUpdatingWatched: Bool
    let isFavorite: Bool
    let inWatchlist: Bool
    let onSetFavorite: ((String, Bool) async -> PersonalStateOutcome)?
    let onSetWatchlist: ((String, Bool) async -> PersonalStateOutcome)?
    var onOpenMenu: ((String) -> Void)? = nil
    /// A list row: the still on the leading side, then the title, its
    /// metadata and one line of description beside it.
    var isRow = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var actionFeedback = MediaActionFeedback()
    #if os(macOS)
    @State private var hoverRead: Task<Void, Never>?
    #endif
    /// The episode tab chosen on a multi-episode video's card; nil is its
    /// first episode.
    @State private var selectedPartId: String?

    var body: some View {
        Group {
            if isRow {
                // The card's caption beside the still, episode tabs, range
                // tag and translation marker included, with one line of
                // description.
                HStack(alignment: .top, spacing: 12) {
                    thumbnailControls
                    caption
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    thumbnailControls

                    caption
                }
                .frame(width: cardWidth, alignment: .leading)
            }
        }
        .mediaActionFeedback(actionFeedback)
    }


    private var thumbnailControls: some View {
        ZStack {
            Button(action: onSelect) {
                still
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityDescription)

            if let onPlay {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: isRow ? 12 : 15, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: isRow ? 32 : 44, height: isRow ? 32 : 44)
                        .background(Circle().fill(Color.white.opacity(0.94)))
                        // The row's smaller disc keeps a full-size target.
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(playButtonAccessibilityLabel)
            }
        }
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: stillCornerRadius))
        #endif
        .contextMenu {
            if EpisodeSpoilerPreferences.shared.awaitingAnswer {
                Button(.commonRetry, systemImage: "arrow.clockwise") {
                    Task { await EpisodeSpoilerPreferences.shared.refresh() }
                }
            }
            WatchPartyMenuButton(contentId: episode.contentId, title: episode.title ?? "Episode", type: "episode", // i18n-ignore: watch-party payload (D44)
                episode: episode)
            MediaStateMenuItems(
                isWatched: episode.userData?.played == true,
                isFavorite: isFavorite,
                inWatchlist: inWatchlist,
                watchedSubject: "Episode", // i18n-ignore: fragment for MediaStateMenuItems (shared component, not in this group)
                isUpdating: isUpdatingWatched || actionFeedback.isUpdating,
                onToggleWatched: onSetWatched.map { update in
                    { update(episode, !(episode.userData?.played ?? false)) }
                },
                onToggleFavorite: onSetFavorite.map { update in
                    { actionFeedback.perform { await update(episode.contentId, !isFavorite) } }
                },
                onToggleWatchlist: onSetWatchlist.map { update in
                    { actionFeedback.perform { await update(episode.contentId, !inWatchlist) } }
                }
            )
            .onAppear { onOpenMenu?(episode.contentId) }
            #if os(iOS)
            if let metadataSeries {
                MetadataManageMenu(target: .from(episode: episode, part: episode.tabbedPart(selectedId: selectedPartId),
                                                  seriesDetail: metadataSeries, libraryId: metadataLibrary, locale: locale))
            }
            #endif
        }
        #if os(macOS)
        // A Mac menu does not run `onAppear` when it opens, but the pointer
        // rests on the card first. An open menu follows a late answer.
        .onHover { isHovering in
            hoverRead?.cancel()
            guard isHovering else { return }
            hoverRead = Task {
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled { onOpenMenu?(episode.contentId) }
            }
        }
        #endif
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: isRow ? 3 : 4) {
            Button(action: onSelect) {
                captionHeader
            }
            .buttonStyle(.plain)
            // The thumbnail exposes the same action and the episode's name.
            .accessibilityHidden(true)

            if let parts = episode.tabbedParts, let selectedPart = episode.tabbedPart(selectedId: selectedPartId) {
                PhoneEpisodePartTabs(
                    parts: parts,
                    selectedId: selectedPart.contentId,
                    onSelect: { selectedPartId = $0 }
                )
                .padding(.vertical, 2)
                partDescription(selectedPart)
            } else {
                Button(action: onSelect) {
                    overviewText(episode.overview)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                if reservesPartTabs, !dynamicTypeSize.isAccessibilitySize {
                    Self.partTabsPlaceholder(isCurrent: isCurrent)
                }
            }
        }
        .captionWidth(captionWidth)
    }

    /// The caption's width: the card's, or the rest of a list row.
    private var captionWidth: CGFloat? {
        isRow ? nil : cardWidth
    }

    /// The tabs and title line a tabbed card adds, invisible, plus the Now
    /// Viewing tag the selected tabbed card may carry, so no card in the row
    /// is taller than the ones the row was measured from.
    static func partTabsPlaceholder(isCurrent: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !isCurrent {
                nowViewingTag
            }
            PhoneEpisodePartTabs(
                parts: [EpisodePart(contentId: "", episodeNumber: 0, title: nil, overview: nil, machineTranslatedFields: nil)],
                selectedId: "",
                onSelect: { _ in }
            )
            .padding(.vertical, 2)
            Text(verbatim: " ")
                .font(.caption.weight(.semibold))
        }
        .hidden()
        .accessibilityHidden(true)
    }

    /// The chosen episode's title on its own line, then its description, in
    /// the card's usual description clamp.
    private func partDescription(_ part: EpisodePart) -> some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 2) {
                if let title = part.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(titleColor)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .multilineTextAlignment(.leading)
                }
                overviewText(part.overview)
            }
            // Keep the full clamp: the row is sized by the cards built first.
            .fixedSize(horizontal: false, vertical: true)
            .captionWidth(captionWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var captionHeader: some View {
        VStack(alignment: .leading, spacing: isRow ? 3 : 4) {
            if isCurrent {
                Self.nowViewingTag
            }

            Text(EpisodeCardCaption.railTitle(for: episode, episodeLabels: episodeLabels, locale: locale))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(titleColor)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .multilineTextAlignment(.leading)

            let rangeCount = episode.rangeCountText(locale: locale)
            let metadataLine = EpisodeCardCaption.railMetadata(for: episode)
            if rangeCount != nil || metadataLine != nil || showsMachineTranslationMarker {
                HStack(spacing: 6) {
                    if let rangeCount {
                        EpisodeRangeTag(text: rangeCount)
                    }
                    if let metadataLine {
                        Text(metadataLine)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .multilineTextAlignment(.leading)
                    }
                    if showsMachineTranslationMarker {
                        MachineTranslatedLabel(compact: true)
                    }
                }
            }
        }
        .captionWidth(captionWidth)
        .contentShape(Rectangle())
    }

    /// A hidden description is left out; the title and metadata stay so the
    /// card still identifies the episode.
    @ViewBuilder
    private func overviewText(_ overview: String?) -> some View {
        if !spoilers.hidesOverview(for: watchState), let overview, !overview.isEmpty {
            let description = Text(overview)
                .font(.caption)
                .foregroundStyle(Color.siloSecondaryText)
                .lineSpacing(isRow ? 0 : 2)
                .multilineTextAlignment(.leading)
                .captionWidth(captionWidth)
            if isRow {
                // A list row is as tall as its still; one line keeps it so.
                description.lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
            } else if dynamicTypeSize.isAccessibilitySize {
                description
            } else {
                description.lineLimit(3, reservesSpace: true)
            }
        }
    }

    /// The description shown under the title was machine-translated by AI:
    /// the chosen episode tab's description, else the row's own.
    private var showsMachineTranslationMarker: Bool {
        guard !spoilers.hidesOverview(for: watchState) else { return false }
        let shown = episode.tabbedPart(selectedId: selectedPartId)
        let overview = shown.map(\.overview) ?? episode.overview
        let fields = shown.map(\.machineTranslatedFields) ?? episode.machineTranslatedFields
        return overview?.isEmpty == false && MachineTranslation.isOverviewMarked(fields)
    }

    private var titleColor: Color {
        isCurrent ? .siloOnSurface : Color.siloOnSurface.opacity(0.92)
    }

    private static var nowViewingTag: some View {
        Text(.detailNowViewing)
            .font(.caption2.weight(.heavy))
            .tracking(0.8)
            .foregroundColor(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.white))
    }

    /// "Play season 1, episode 2", or "Play Lakers vs Celtics" for a
    /// date-labeled series (its date when untitled).
    private var playButtonAccessibilityLabel: Text {
        if let name = EpisodeLabel.datedSeriesName(
            title: episode.title, season: episode.seasonNumber, episode: episode.episodeNumber,
            end: episode.episodeNumberEnd, style: .spoken,
            labels: episodeLabels, airDate: episode.airDate, locale: locale
        ) {
            return Text(.detailPlayEpisodeCode(name))
        }
        if episode.isMultiEpisode {
            // "Play Season 1, Episodes 4 to 5", as the card reads its code.
            return Text(.detailPlayEpisodeCode(EpisodeLabel.code(
                season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
                style: .spoken, locale: locale
            )))
        }
        return Text(.detailPlaySeasonEpisode(LocaleFormat.integer(episode.seasonNumber), LocaleFormat.integer(episode.episodeNumber)))
    }

    private var accessibilityDescription: String {
        PhoneEpisodeFormatting.accessibilityDescription(
            for: episode, isCurrent: isCurrent, episodeLabels: episodeLabels, locale: locale
        )
    }

    private var spoilers: EpisodeSpoilerSettings {
        EpisodeSpoilerPreferences.shared.settings
    }

    private var watchState: EpisodeWatchState {
        EpisodeWatchState(episode.userData)
    }

    private var still: some View {
        ZStack(alignment: .bottom) {
            AsyncImageView(
                url: episode.stillUrl ?? "",
                thumbhash: episode.stillThumbhash,
                targetSize: CGSize(width: cardWidth, height: stillHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                // The play button sits where the mark would.
                placeholderSymbol: onPlay == nil ? ArtworkPlaceholderSymbol.television : nil
            )
            .frame(width: cardWidth, height: stillHeight)
            .episodeSpoilerBlur(spoilers.hidesImage(for: watchState, isEpisodeStill: episode.stillIsEpisodeStill))
            .clipped()

            if episode.userData?.played == true {
                Color.black.opacity(0.32)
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
        .overlay(
            RoundedRectangle(cornerRadius: stillCornerRadius)
                .stroke(borderColor, lineWidth: borderWidth)
        )
        .animation(.easeOut(duration: 0.18), value: isCurrent)
    }

    private var borderColor: Color {
        isCurrent ? Color.white.opacity(0.7) : .clear
    }

    private var borderWidth: CGFloat {
        isCurrent ? 2 : 0
    }

    private var progressFraction: Double? {
        PhoneEpisodeFormatting.progressFraction(for: episode)
    }
}

private extension View {
    /// A fixed width, or all the width offered when `width` is nil.
    @ViewBuilder
    func captionWidth(_ width: CGFloat?) -> some View {
        if let width {
            frame(width: width, alignment: .leading)
        } else {
            frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One tab per episode a multi-episode video plays ("E4", "E5"), styled
/// like the season chips. Choosing one swaps the title and description
/// under it in place.
struct PhoneEpisodePartTabs: View {
    let parts: [EpisodePart]
    let selectedId: String
    let onSelect: (String) -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        // Scrolls so a long range stays reachable inside the fixed-width
        // episode card instead of spilling into the next one.
        ScrollView(.horizontal, showsIndicators: false) {
            // Its own drag rail on the Mac: a drag here otherwise stops at
            // this scroll view and moves neither it nor the episode rail.
            tabs.mouseDragScrolling()
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(.vertical, -6)
    }

    private var tabs: some View {
        HStack(spacing: 6) {
            ForEach(parts) { part in
                let isSelected = part.contentId == selectedId
                Button {
                    onSelect(part.contentId)
                } label: {
                    Text(part.tabCode)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 26)
                        .foregroundStyle(isSelected ? Color.black : Color.white)
                        .background {
                            if isSelected {
                                Capsule().fill(Color.white)
                            } else {
                                Capsule()
                                    .fill(Color.white.opacity(0.06))
                                    .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1))
                            }
                        }
                        // A comfortable touch target around the compact tab.
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(part.tabSpoken(locale: locale))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}
#endif
