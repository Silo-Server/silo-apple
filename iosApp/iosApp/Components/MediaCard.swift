import SwiftUI

/// Artwork shape for a `MediaCard`.
/// The 2:3 shape of every poster card. A book's cover can be square, as an
/// audiobook's is; `AsyncImageView.showsWholeCover` fits it inside.
enum PosterShape {
    static func size(width: CGFloat) -> CGSize {
        CGSize(width: width, height: width * 1.5)
    }
}

/// `subtitle` is the card's second caption line, spoken in place of the year.
/// An episode card's line is its code and title, which `episodeLabel` already
/// spells out, so that card keeps its year.
func mediaCardAccessibilityLabel(
    title: String,
    episodeLabel: String?,
    year: Int?,
    subtitle: String? = nil,
    isWatched: Bool,
    locale: Locale = AppLanguage.formattingLocale
) -> String {
    var components = [title]
    let hasEpisodeLabel = episodeLabel?.isEmpty == false
    if let episodeLabel, hasEpisodeLabel {
        components.append(episodeLabel)
    }
    if let subtitle, !hasEpisodeLabel {
        components.append(subtitle)
    } else if let year {
        components.append(LocaleFormat.integer(year, locale: locale))
    }
    if isWatched {
        components.append(AppLanguage.string(.shellCardWatched, locale: locale))
    }
    return components.joined(separator: ", ")
}

/// The caption and VoiceOver use the same episode count, date and runtime.
struct EpisodeRailMetadata {
    let rangeCount: String?
    let dateAndRuntime: String?

    init(_ episode: EpisodeListItem, locale: Locale) {
        rangeCount = episode.rangeCountText(locale: locale)
        dateAndRuntime = EpisodeCardCaption.railMetadata(for: episode)
    }

    var spoken: String {
        [rangeCount, dateAndRuntime].compactMap { $0 }.joined(separator: ", ")
    }
}

/// What a screen reader reads for an episode card in a season rail: a
/// multi-episode video reads its range, its first episode's title and its
/// episode count ("Season 1, Episodes 4 to 5, Aliens of London (1), 2 episodes, …").
func episodeRailAccessibilityLabel(
    for episode: EpisodeListItem,
    isCurrent: Bool,
    isPlayed: Bool,
    episodeLabels: String? = nil,
    metadata: EpisodeRailMetadata? = nil,
    locale: Locale = AppLanguage.formattingLocale
) -> String {
    episodeRailAccessibilityLabel(
        seasonNumber: episode.seasonNumber,
        episodeNumber: episode.episodeNumber,
        episodeNumberEnd: episode.episodeNumberEnd,
        title: episode.title,
        metadata: (metadata ?? EpisodeRailMetadata(episode, locale: locale)).spoken,
        isCurrent: isCurrent,
        isPlayed: isPlayed,
        episodeLabels: episodeLabels,
        airDate: episode.airDate,
        locale: locale
    )
}

func episodeRailAccessibilityLabel(
    seasonNumber: Int,
    episodeNumber: Int,
    episodeNumberEnd: Int? = nil,
    title: String?,
    metadata: String?,
    isCurrent: Bool,
    isPlayed: Bool,
    episodeLabels: String? = nil,
    airDate: String? = nil,
    locale: Locale = AppLanguage.formattingLocale
) -> String {
    var components: [String] = []
    if let name = EpisodeLabel.datedSeriesName(
        title: title, season: seasonNumber, episode: episodeNumber, end: episodeNumberEnd, style: .spoken,
        labels: episodeLabels, airDate: airDate, locale: locale
    ) {
        // A date-labeled series (sports): the code means nothing.
        components.append(name)
    } else {
        components.append(EpisodeLabel.code(
            season: seasonNumber, episode: episodeNumber, end: episodeNumberEnd, style: .spoken, locale: locale
        ))
        if let title, !title.isEmpty {
            components.append(title)
        }
    }
    if let metadata, !metadata.isEmpty {
        components.append(metadata)
    }
    if isCurrent {
        components.append(AppLanguage.string(.detailA11YNowViewing, locale: locale))
    }
    if isPlayed {
        components.append(AppLanguage.string(.shellCardWatched, locale: locale))
    }
    return components.joined(separator: ", ")
}

extension EnvironmentValues {
    /// The party picker supplies a private dismissal only for its own history cards.
    @Entry var watchPartyCardRemoval: ((String, Bool) -> (() -> Void)?)? = nil
}

/// A poster-style media card with title, year, and optional progress.
/// On tvOS the card uses `TVCardOutlineButtonStyle`, which lifts and
/// outlines the poster on focus.
struct MediaCard: View {
    let title: String
    let posterUrl: String
    var thumbhash: String? = nil
    var episodeWatchState: EpisodeWatchState? = nil
    var imageIsEpisodeStill: Bool? = nil
    /// Catalog type ("movie", "series", "episode", …). Picks the mark shown
    /// when the poster is missing.
    var mediaType: String? = nil
    var year: Int? = nil
    /// Secondary caption line drawn in place of the year — episode cards pass
    /// "S01E02 · Pilot" so the code and episode title sit under the series
    /// name, and series cards pass the years they ran (`CardYears`). Always
    /// one line; see `EpisodeCardCaption`.
    var subtitle: String? = nil
    var progress: Double? = nil
    var userState: MediaItemUserState? = nil
    /// Data for the optional overlay badges (resolution, ratings, …).
    /// `nil` skips overlay rendering on this card — callers that
    /// don't have an `OverlaySummary` available (e.g. people /
    /// collection thumbnails) leave this off.
    var overlayData: OverlayData? = nil
    let action: () -> Void
    /// tvOS-only shortcut invoked by the remote's Play/Pause button while
    /// this card owns focus. Select continues to invoke `action`.
    var playAction: (() -> Void)? = nil
    /// tvOS-only: binding to the parent row's `@FocusState` so the parent
    /// can route default focus (`defaultFocus(_:_:priority: .userInitiated)`)
    /// to a specific card. Pass `nil` for callers that don't need row-level
    /// focus targeting.
    var focusedItemId: FocusState<String?>.Binding? = nil

    var contentId: String? = nil
    /// An episode card's series and episode. When set, a tap opens the
    /// series on that episode instead of loading the episode first.
    var seriesContext: SeriesDetailContext? = nil
    var collectionTargetTitle: String? = nil
    /// The item behind the card. A tap offers it to the page it opens,
    /// which draws from it until its own detail loads.
    var detailSeedSource: DetailSeedSource? = nil
    var contextPlayTitle: String? = nil
    var contextDetailTitle: String? = nil
    var onOpenContextDetail: (() -> Void)? = nil
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    /// Overrides the theme's default card width, before the poster-size
    /// preference scales it. Callers pass
    /// `SiloTheme.Skyline.densePosterCardWidth` for Skyline's dense tvOS
    /// rows, or a width fitted to a grid's columns. The poster keeps its
    /// aspect ratio.
    var cardWidthOverride: CGFloat? = nil
    /// Episode context retained for the card's accessibility label. Episode
    /// numbers are intentionally not drawn over poster artwork.
    var episodeAccessibilityLabel: String? = nil
    /// Fires after a favorite/watchlist toggle from the card's context
    /// menu commits server-side, with the item's new state. Favorites /
    /// Watchlist grids use it to drop the card from the list in place.
    var onUserStateChanged: ((MediaItemUserState) -> Void)? = nil
    /// Draws the card as this movie box set: its label and film count over
    /// the poster. Pass `progress` for its watched share and no `contentId`,
    /// so a tap runs `action` and the card has no title menu.
    var boxSet: CatalogBoxSet? = nil
    /// Outlines the poster and labels it THIS FILM: the movie whose page
    /// shows this card in its box set row.
    var marksCurrentFilm = false

    /// A picker can use the same card and state menu with its own tap route.
    var usesProvidedTapAction = false
    var opensContinueWatching = false

    /// Set by a list that keeps its cards' state (`MediaCardStates`).
    /// Otherwise the state lives and goes with the card.
    var keptState: MediaCardState? = nil
    @State private var ownState = MediaCardState()
    private var personalState: MediaCardPersonalState { (keptState ?? ownState).personal }
    private var zoomSourceID: UUID { (keptState ?? ownState).zoomSourceID }
    @EnvironmentObject private var overlayStore: OverlayPrefsStore
    @Environment(\.browseLibraryId) private var browseLibraryId
    #if !os(tvOS)
    @State private var isShowingAddToCollection = false
    @Environment(AppRouter.self) private var router
    #endif
    @Environment(\.locale) private var locale

    @Environment(\.watchPartyCardRemoval) private var watchPartyCardRemoval

    private var partyRemoval: (() -> Void)? {
        guard let contentId else { return nil }
        return watchPartyCardRemoval?(contentId, false)
    }

    private var cardWidth: CGFloat { artworkSize.width }
    private var cardHeight: CGFloat { artworkSize.height }
    private var artworkSize: CGSize {
        Self.artworkSize(cardWidthOverride: cardWidthOverride)
    }

    /// The size a card draws its artwork at, at the current card-size setting.
    static func artworkSize(cardWidthOverride: CGFloat?) -> CGSize {
        let width = (cardWidthOverride ?? SiloTheme.posterCardWidth)
            * UICustomizationPreferences.shared.cardPresentation.posterSize.scale
        return PosterShape.size(width: width)
    }

    var body: some View {
        cardBody.mediaActionFeedback(personalState.feedback)
    }

    private var hasManagementActions: Bool {
        #if os(iOS)
        managementTarget != nil
        #else
        false
        #endif
    }

    #if os(iOS)
    private var managementTarget: MetadataCurationTarget? {
        guard boxSet == nil, seriesContext == nil, let contentId, let access = SessionConfiguration.shared.metadataAccess,
              let target = MetadataCurationTarget.fromCard(contentId: contentId, mediaType: mediaType,
                  title: title, year: year, libraryId: browseLibraryId, posterUrl: posterUrl),
              MetadataManageMenu.available(target, card: true, access: access) else { return nil }
        return target
    }
    #endif

    private var cardBody: some View {
        #if os(tvOS)
        // tvOS: button label is just the poster (so the card style lifts the image),
        // then a title caption lives outside the button and reacts to focus via FocusState.
        FocusableMediaCard(
            title: title,
            year: year,
            subtitle: subtitle,
            episodeAccessibilityLabel: episodeAccessibilityLabel,
            cardWidth: cardWidth,
            cardHeight: cardHeight,
            action: action,
            playAction: playAction,
            focusedItemId: focusedItemId,
            itemId: contentId,
            isWatched: isPlayed,
            contextPlayTitle: contextPlayTitle,
            contextDetailTitle: contextDetailTitle,
            onOpenContextDetail: onOpenContextDetail,
            onRemoveFromContinueWatching: partyRemoval ?? onRemoveFromContinueWatching,
            removalTitle: partyRemoval == nil ? .cardMenuRemoveContinueWatching : .watchPartyNextHide,
            stateMenu: stateMenu
        ) {
            posterImage
        }
        .onChange(of: userState) { _, _ in
            personalState.reset()
        }
        #else
        iosCardButton.mediaCardMenu(
            hasStateActions: hasStateActions,
            hasExtraActions: hasManagementActions,
            extra: {
                #if os(iOS)
                if let managementTarget { MetadataManageMenu(target: managementTarget, card: true) }
                #endif
            },
            removalTitle: partyRemoval == nil ? removalTitle : .watchPartyNextHide,
            remove: partyRemoval ?? onRemoveFromContinueWatching
        ) { stateMenu }
        .onChange(of: userState) { _, _ in
            personalState.reset()
        }
        .sheet(isPresented: $isShowingAddToCollection) {
            if let targetId = addToCollectionTargetId {
                IOSAddToCollectionSheet(
                    contentId: targetId,
                    itemTitle: collectionTargetTitle ?? title
                )
            }
        }
        .frame(width: cardWidth)
        #endif
    }

    #if !os(tvOS)
    private var iosCardButton: some View {
        Button {
            guard let contentId, !usesProvidedTapAction else {
                action()
                return
            }
            if opensContinueWatching, case .section(let item)? = detailSeedSource {
                router.presentContinueWatchingDetail(for: item, libraryId: browseLibraryId, zoomSourceID: zoomSourceID)
                return
            }
            let destinationId = seriesContext?.seriesContentId ?? identity?.pageId ?? contentId
            DetailSeedStore.offer(detailSeedSource, opening: destinationId)
            router.presentItemDetail(
                contentId: destinationId,
                libraryId: browseLibraryId,
                resumeContext: seriesContext,
                editionId: identity?.pageEditionId,
                zoomSourceID: zoomSourceID
            )
        } label: {
            cardContent
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityIdentifier(contentId.map { "card.\($0)" } ?? "card")
    }

    private var removalTitle: LocalizedStringResource {
        if case .section(let item)? = detailSeedSource { return HomeDismissal.menuTitle(for: item) }
        return .cardMenuRemoveContinueWatching
    }
    #endif

    private var hasStateActions: Bool {
        onSetWatched != nil || (contentId != nil && userState != nil)
    }

    /// Which IDs the card's menu and tap send. The card that built it knows
    /// a book's editions; `contentId` alone doesn't.
    private var identity: TitleIdentity? {
        guard let contentId else { return nil }
        if let title = detailSeedSource?.identity, title.contentId == contentId { return title }
        return TitleIdentity(type: mediaType ?? "", contentId: contentId)
    }

    #if !os(tvOS)
    private var addToCollectionTargetId: String? {
        guard contentId != nil, userState != nil else { return nil }
        if let mediaType, SiloMediaType.isEpisode(mediaType) {
            if case .section(let item)? = detailSeedSource { return item.seriesId }
            return seriesContext?.seriesContentId
        }
        return seriesContext?.seriesContentId ?? identity?.personalId
    }
    #endif

    private var stateMenu: MediaStateMenuItems? {
        #if !os(tvOS)
        let add: (() -> Void)? = addToCollectionTargetId != nil ? { isShowingAddToCollection = true } : nil
        #else
        let add: (() -> Void)? = nil
        #endif
        let seriesId: String?
        if case .section(let item)? = detailSeedSource, item.isEpisodeItem {
            seriesId = item.seriesId
        } else {
            seriesId = seriesContext?.seriesContentId
        }
        return personalState.menuItems(
            title: identity,
            libraryId: browseLibraryId,
            userState: userState,
            seriesId: seriesId,
            onSetWatched: onSetWatched,
            onAddToCollection: add,
            onApplied: onUserStateChanged
        )
    }

    #if !os(tvOS)
    private var cardContent: some View {
        PosterCardLayout(title: title, width: cardWidth) {
            posterImage.detailZoomSource(zoomSourceID)
        } metadata: {
            if let secondLine = subtitle ?? year.map({ LocaleFormat.integer($0, locale: locale) }) {
                Text(secondLine)
                    .font(.siloCardMetadata)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
        }
    }
    #endif

    // MARK: - Subviews

    private var hidesEpisodeStill: Bool {
        guard var state = episodeWatchState else { return false }
        state.played = isPlayed
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: state, isEpisodeStill: imageIsEpisodeStill)
    }

    private var posterImage: some View {
        ZStack(alignment: .bottom) {
            AsyncImageView(
                url: posterUrl,
                thumbhash: thumbhash,
                targetSize: CGSize(width: cardWidth, height: cardHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(mediaType),
                showsWholeCover: mediaType.map(SiloMediaType.isBookOrAudiobook) ?? false
            )
                .episodeSpoilerBlur(hidesEpisodeStill)
                .frame(width: cardWidth, height: cardHeight)

            CardOverlays(
                data: overlayStore.enabled ? overlayData : nil,
                played: isPlayed,
                episodesLeft: personalState.episodesLeft(userState),
                prefs: overlayStore.prefs,
                images: overlayStore.images,
                hasProgressBar: (progress ?? 0) > 0
            )
            .frame(width: cardWidth, height: cardHeight)

            if let boxSet {
                BoxSetCardBadges(boxSet: boxSet)
                    .frame(width: cardWidth, height: cardHeight)
            }

            if let progress, progress > 0 {
                ProgressBar(value: progress, belowCornerLabel: boxSet != nil)
            }

            #if !os(tvOS)
            DownloadedBadgeOverlay(contentId: identity?.downloadId, padding: 6, clearsProgressBar: (progress ?? 0) > 0)
            #endif
        }
        .frame(width: cardWidth, height: cardHeight)
        // One mask for every layer, so overlays and the progress bar stay
        // inside the rounded corners.
        .clipShape(RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius, style: .continuous))
        #if !os(tvOS)
        .overlay(
            RoundedRectangle(cornerRadius: SiloTheme.posterCornerRadius, style: .continuous)
                .stroke(SiloTheme.cardBorderColor, lineWidth: SiloTheme.cardBorderWidth)
        )
        #endif
        .overlay {
            if marksCurrentFilm {
                BoxSetCurrentFilmMarker()
            }
        }
        .background(alignment: .top) {
            if boxSet != nil {
                BoxSetCardSleeves(width: cardWidth)
            }
        }
    }

    private var isPlayed: Bool { personalState.isPlayed(userState) }

    private var accessibilityDescription: String {
        if let boxSet { return boxSet.accessibilityLabel }
        let label = mediaCardAccessibilityLabel(
            title: title,
            episodeLabel: episodeAccessibilityLabel,
            year: year,
            subtitle: subtitle,
            isWatched: isPlayed,
            locale: locale
        )
        return marksCurrentFilm ? label + ", " + AppLanguage.string(.shellCardThisFilm, locale: locale) : label
    }

}

#if !os(tvOS)
/// The shared poster and one-line caption layout. Collections and Requests
/// supply their own artwork badges and metadata without acquiring a media menu.
struct PosterCardLayout<Artwork: View, Metadata: View>: View {
    let title: String
    let width: CGFloat
    @ViewBuilder let artwork: () -> Artwork
    @ViewBuilder let metadata: () -> Metadata

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            artwork()
            Text(title)
                .font(.siloCardTitle)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
                .truncationMode(.tail)
            metadata()
        }
        .frame(width: width, alignment: .leading)
        // Placeholder artwork ignores hits. Keep the whole card tappable.
        .contentShape(Rectangle())
    }
}
#endif

// MARK: - tvOS Focusable wrapper

#if os(tvOS)
/// Wraps a poster inside an outlined card button so the image lifts on
/// focus, and renders a title + year below that highlights on focus.
private struct FocusableMediaCard<Content: View>: View {
    let title: String
    let year: Int?
    /// Replaces the year on the metadata line when present.
    let subtitle: String?
    let episodeAccessibilityLabel: String?
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    let action: () -> Void
    let playAction: (() -> Void)?
    /// Parent row's focus tracking binding. When paired with `itemId`,
    /// the button binds via `.focused(_, equals: itemId)` so the row's
    /// `defaultFocus(... priority: .userInitiated)` can land focus here
    /// on d-pad entry.
    let focusedItemId: FocusState<String?>.Binding?
    let itemId: String?
    let isWatched: Bool
    let contextPlayTitle: String?
    let contextDetailTitle: String?
    let onOpenContextDetail: (() -> Void)?
    let onRemoveFromContinueWatching: (() -> Void)?
    let removalTitle: LocalizedStringResource
    let stateMenu: MediaStateMenuItems?
    @ViewBuilder var content: () -> Content
    @State private var isMenuOpen = false
    @Environment(\.locale) private var locale

    @ViewBuilder
    var body: some View {
        if let focusedItemId, let itemId {
            card(focusedItemId: focusedItemId, itemId: itemId, standaloneFocused: nil)
        } else {
            TVStandaloneCardFocus { binding in
                card(focusedItemId: nil, itemId: nil, standaloneFocused: binding)
            }
        }
    }

    private func card(
        focusedItemId: FocusState<String?>.Binding?,
        itemId: String?,
        standaloneFocused: FocusState<Bool>.Binding?
    ) -> some View {
        VStack(alignment: .leading, spacing: tvMediaCardCaptionSpacing) {
            mediaButton(
                focusedItemId: focusedItemId,
                itemId: itemId,
                standaloneFocused: standaloneFocused
            )

            TVMediaCardCaption(
                title: title,
                secondLine: subtitle ?? year.map { LocaleFormat.integer($0, locale: locale) },
                cardWidth: cardWidth,
                cardHeight: cardHeight,
                focusedItemId: focusedItemId,
                itemId: itemId,
                standaloneFocused: standaloneFocused,
                isMenuOpen: isMenuOpen,
                spacing: tvMediaCardCaptionSpacing
            )
        }
        .frame(width: cardWidth)
    }

    @ViewBuilder
    private func mediaButton(
        focusedItemId: FocusState<String?>.Binding?,
        itemId: String?,
        standaloneFocused: FocusState<Bool>.Binding?
    ) -> some View {
        let button = Button(action: action) {
            content()
        }
        .buttonStyle(TVCardOutlineButtonStyle())
        .applyCardFocus(
            focusedItemId,
            itemId: itemId,
            standaloneBinding: standaloneFocused
        )
        .applyPlayPauseAction(playAction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityIdentifier(self.itemId.map { "card.\($0)" } ?? "card")

        button.mediaCardMenu(
            isOpen: $isMenuOpen,
            playTitle: contextPlayTitle,
            play: playAction,
            detailTitle: contextDetailTitle,
            openDetail: onOpenContextDetail,
            removalTitle: removalTitle,
            remove: onRemoveFromContinueWatching,
            locale: locale
        ) { stateMenu }
    }

    private var accessibilityDescription: String {
        mediaCardAccessibilityLabel(
            title: title,
            episodeLabel: episodeAccessibilityLabel,
            year: year,
            subtitle: subtitle,
            isWatched: isWatched,
            locale: locale
        )
    }

}

private let tvMediaCardCaptionSpacing: CGFloat = 22

/// Only cards outside a managed row need their own focus state. Keeping this
/// dynamic property out of row cards avoids invalidating their full button
/// and context-menu bodies when the shared focus environment changes.
private struct TVStandaloneCardFocus<Content: View>: View {
    @FocusState private var isFocused: Bool
    @ViewBuilder var content: (FocusState<Bool>.Binding) -> Content

    var body: some View {
        content($isFocused)
    }
}

/// Only the caption reads focus. The card button owns its lift and
/// outline without rebuilding its artwork and menu when a caption highlights.
struct TVMediaCardCaption: View {
    let title: String
    let secondLine: String?
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    let focusedItemId: FocusState<String?>.Binding?
    let itemId: String?
    let standaloneFocused: FocusState<Bool>.Binding?
    /// The card's long-press menu is open and has the focus.
    let isMenuOpen: Bool
    let spacing: CGFloat

    private var isFocused: Bool {
        if isMenuOpen { return true }
        guard let focusedItemId, let itemId else { return standaloneFocused?.wrappedValue ?? false }
        return focusedItemId.wrappedValue == itemId
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.siloPosterTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .tvCardTitleFocus(isFocused: isFocused)
                .frame(width: cardWidth, alignment: .leading)

            if let secondLine {
                Text(secondLine)
                    .font(.siloPosterMetadata)
                    .tvCardSubtitleFocus(isFocused: isFocused)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: cardWidth, alignment: .leading)
                    .clipped()
            }
        }
        .frame(width: cardWidth, alignment: .leading)
        .tvCardCaptionFocus(
            isFocused: isFocused,
            posterOverhang: TVCardOutlineButtonStyle.focusedOverhang(forHeight: cardHeight),
            spacing: spacing
        )
    }
}

extension View {
    @ViewBuilder
    func applyPlayPauseAction(_ action: (() -> Void)?) -> some View {
        if let action {
            self.onPlayPauseCommand(perform: action)
        } else {
            self
        }
    }

    /// Use exactly one focus binding: the parent row's item ID when managed,
    /// otherwise the card's local Boolean for standalone grids.
    @ViewBuilder
    func applyCardFocus(
        _ binding: FocusState<String?>.Binding?,
        itemId: String?,
        standaloneBinding: FocusState<Bool>.Binding?
    ) -> some View {
        if let binding, let itemId {
            self.focused(binding, equals: itemId)
        } else if let standaloneBinding {
            self.focused(standaloneBinding)
        } else {
            self
        }
    }
}
#endif
