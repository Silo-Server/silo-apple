#if os(tvOS)
import SwiftUI

/// Movie detail for tvOS: a full-width hero with Play, the version/audio/
/// subtitle selectors and More, then cast, trailers and extras, the box set,
/// the movie's collections, recommendations and details rails.
struct TVMovieDetailView: View {
    let detail: ItemDetail
    let isFavorite: Bool
    let inWatchlist: Bool
    let isWatched: Bool
    /// The box set the movie belongs to; nil draws no row.
    var boxSet: CatalogBoxSetDetail? = nil
    /// The collections holding the movie; nil draws no row.
    var itemCollections: CatalogItemCollections? = nil
    let selectedVersionFileId: Int?
    /// The edition picked on this visit; nil opens on the last-played one.
    let selectedEditionId: String?
    let selectedAudioTrackIndex: Int?
    let selectedSubtitleTrackIndex: Int?
    /// True once the user explicitly resets subtitles to "Auto" this visit.
    /// The server override was just cleared, but `detail.effectiveSubtitle*`
    /// still describes the old manual pick until the next refetch — suppress
    /// it so the "Auto: …" preview doesn't echo the cleared selection.
    var subtitleOverrideCleared: Bool = false
    /// Merged remote-video + local-extra rail, already shaped by the call
    /// site (which owns the YouTube-app availability probe that decides
    /// whether remote cards exist at all). Empty hides the rail.
    let trailerEntries: [TrailerRailEntry]
    let onSelectTrailer: (TrailerRailEntry) -> Void
    let onPlay: (_ startFromBeginning: Bool) -> Void
    let onSelectVersion: (Int?) -> Void
    let onSelectEdition: (String) -> Void
    let onSelectAudioTrack: (Int?) -> Void
    let onSelectSubtitleTrack: (Int?) -> Void
    let onToggleFavorite: () -> Void
    let onToggleWatchlist: () -> Void
    let onToggleWatched: () -> Void
    /// Nil hides Not interested: the server predates it.
    var isNotInterested: Bool? = nil
    var onToggleNotInterested: (() -> Void)? = nil
    let onPersonTap: (String) -> Void
    let onNavigateToItem: (String) -> Void
    /// On-view description translation status, drawn inside the synopsis.
    var synopsisStatus: DescriptionTranslationStatus? = nil
    /// Translate Description in the More menu; nil hides it. A More-menu
    /// item keeps the action reachable without adding a focus stop to the
    /// hero, whose synopsis is deliberately not focusable.
    var onTranslateDescription: (() -> Void)? = nil
    /// The viewer's rating, 1...10, nil when unrated.
    var userRating: Int? = nil
    /// False on the card's provisional copy of the page: the star button is
    /// shown but takes no input yet.
    var canRate = false
    /// Nil removes the rating. Nil hides the star button.
    var onSetRating: ((Int?) -> Void)? = nil

    @Namespace private var detailFocusNamespace
    /// Moves the page as focus changes region. Held by reference, so those
    /// moves never re-evaluate the page.
    @State private var pageScroller = TVDetailPageScroller()
    /// True while the star button edits; the page below the action row is
    /// disabled meanwhile so remote presses have nowhere else to go.
    @State private var isRatingEditing = false
    @State private var collectionsModel: AddToCollectionModel?
    @ObservedObject private var profilePrefsStore = ProfilePrefsStore.shared
    @Environment(\.locale) private var locale

    var body: some View {
        TVDetailPageSurface(backdropURL: detail.backdropUrl) {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    TVDetailHero(
                        title: detail.title,
                        logoUrl: detail.logoUrl,
                        backdropUrl: detail.backdropUrl,
                        backdropThumbhash: detail.backdropThumbhash,
                        eyebrow: nil,
                        sourceTokens: TVHeroMetadata.movieSourceTokens(from: detail, locale: locale),
                        ratingChip: TVHeroMetadata.contentRatingChip(from: detail),
                        overlayData: OverlayData.from(detail),
                        overview: detail.overview,
                        synopsisStatus: synopsisStatus,
                        factsLine: TVHeroMetadata.movieFactsLine(from: detail, version: currentVersion),
                        ratings: detail.displayRatings,
                        personalRating: TVHeroPersonalRating(score: userRating, isSeries: false),
                        starringText: TVHeroMetadata.starringText(from: detail, locale: locale),
                        playbackSummary: TVPlaybackSelectionSummary.make(
                            currentVersion: currentVersion,
                            selectedVersionFileId: selectedVersionFileId,
                            selectedAudioTrackIndex: selectedAudioTrackIndex,
                            selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                            subtitleMode: subtitleOverrideCleared
                                ? nil
                                : detail.effectiveSubtitleMode,
                            subtitleSignature: subtitleOverrideCleared
                                ? nil
                                : detail.effectiveSubtitleTrackSignature,
                            preferredSubtitleLanguage: profilePrefsStore.preferredSubtitleLanguage,
                            showForcedSubtitles: detail.showsForcedSubtitles,
                            locale: locale
                        ),
                        actions: { actionColumn },
                        belowSynopsis: { EmptyView() }
                    )

                    VStack(alignment: .leading, spacing: TVDetailLayout.bodySectionSpacing) {
                        if let cast = detail.cast, !cast.isEmpty {
                            castSection(cast: cast)
                        }
                        trailersSection
                        if let boxSet {
                            TVBoxSetRow(
                                boxSet: boxSet,
                                currentContentId: detail.contentId,
                                onFocusChange: centerOnFocus(ScrollSection.boxSet)
                            )
                            .tvDetailScrollAnchor(pageScroller, id: ScrollSection.boxSet)
                        }
                        if let collections = ItemCollectionsRowContent(itemCollections) {
                            TVItemCollectionsRow(
                                content: collections,
                                onFocusChange: centerOnFocus(ScrollSection.collections)
                            )
                            .tvDetailScrollAnchor(pageScroller, id: ScrollSection.collections)
                        }
                        similarSection
                        detailsSection
                    }
                    .padding(.horizontal, TVDetailLayout.horizontalInset)
                    .padding(.bottom, TVDetailLayout.pageBottomPadding)
                    .disabled(isRatingEditing)
                }
                .tvDetailPageScroller(pageScroller)
            }
            .ignoresSafeArea()
            .focusScope(detailFocusNamespace)
            .tvActionPopoverHost()
            .onChange(of: detail.contentId) { _, _ in
                collectionsModel = nil
            }
            .alert(
                Text(.homeUpdateFailedTitle),
                isPresented: Binding(
                    get: { collectionsModel?.errorMessage != nil && collectionsModel?.hasMutationError == true },
                    set: { if !$0 { collectionsModel?.clearError() } }
                )
            ) {
                Button(.homeUpdateFailedOk, role: .cancel) {}
            } message: {
                if let error = collectionsModel?.errorMessage {
                    Text(verbatim: error)
                }
            }
        }
        .onDisappear { pageScroller.detach() }
    }

    /// Anchor ids of the sections the page centers when they take focus, as
    /// the series page centers Cast.
    private enum ScrollSection {
        static let cast = "movie-cast"
        static let trailers = "movie-trailers"
        static let boxSet = "movie-box-set"
        static let collections = "movie-collections"
        static let similar = "movie-similar"
    }

    /// A rail's focus callback that centers its section when focus enters
    /// it. Centering keeps the section's heading and the focused card's lift
    /// on screen, which a native reveal sometimes cut off at the top edge.
    private func centerOnFocus(_ section: String) -> (Bool) -> Void {
        { [pageScroller] focused in
            if focused { pageScroller.center(section) }
        }
    }

    // MARK: - Hero actions

    private var actionColumn: some View {
        actionRow
    }

    private var actionRow: some View {
        TVDetailActionRow(
            playTitle: primaryPlayLabel,
            playSubtitle: nil,
            onPlay: { onPlay(false) },
            onStartOver: hasResumeProgress ? { onPlay(true) } : nil,
            inWatchlist: inWatchlist,
            onToggleWatchlist: onToggleWatchlist,
            focusResetKey: detail.contentId,
            initialFocusScope: .page,
            focusNamespace: detailFocusNamespace,
            stabilizesFocusMotion: true,
            primaryButtonWidth: 340,
            rating: ratingInput,
            isRatingEditing: $isRatingEditing,
            onFocusChange: { focused in
                if focused { pageScroller.scrollToTop() }
            },
            playbackSelectors: { focus in
                TVPlaybackActionSelectors(
                    versions: availableVersions,
                    variants: detail.playbackVariants,
                    currentVersion: currentVersion,
                    selectedVersionFileId: selectedVersionFileId,
                    selectedAudioTrackIndex: selectedAudioTrackIndex,
                    selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                    subtitleMode: subtitleOverrideCleared
                        ? nil
                        : detail.effectiveSubtitleMode,
                    subtitleSignature: subtitleOverrideCleared
                        ? nil
                        : detail.effectiveSubtitleTrackSignature,
                    showForcedSubtitles: detail.showsForcedSubtitles,
                    preferredSubtitleLanguage: profilePrefsStore.preferredSubtitleLanguage,
                    onSelectVersion: onSelectVersion,
                    onSelectEdition: onSelectEdition,
                    onSelectAudioTrack: onSelectAudioTrack,
                    onSelectSubtitleTrack: onSelectSubtitleTrack,
                    focus: focus
                )
            },
            moreMenu: { moreMenu }
        )
    }

    private var ratingInput: TVDetailRating? {
        guard SiloMediaType.isMovieLibrary(detail.type), let onSetRating else { return nil }
        return TVDetailRating(
            score: userRating,
            isSeries: false,
            isWatched: isWatched,
            isAvailable: canRate,
            onChange: onSetRating
        )
    }

    // MARK: - More menu

    private enum MoreAction: String {
        case watchParty, favorite, watched, translate, notInterested
    }

    @Environment(AppRouter.self) private var partyRouter
    @Environment(\.browseLibraryId) private var partyLibraryId

    private var moreMenu: some View {
        TVCircleMenuButton(
            title: AppLanguage.string(.detailMore, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailMoreOptions, locale: locale),
            stabilizesFocusMotion: true,
            items: {
                var items: [TVActionPopoverItem] = [
                    TVActionPopoverItem(
                        id: MoreAction.watched.rawValue,
                        title: AppLanguage.string(
                            isWatched ? .detailMoreMarkUnwatched : .detailMoreMarkWatched,
                            locale: locale
                        ),
                        systemImage: isWatched ? "checkmark.circle.fill" : "checkmark.circle"
                    ),
                    TVActionPopoverItem(
                        id: MoreAction.favorite.rawValue,
                        title: AppLanguage.string(
                            isFavorite ? .detailMoreRemoveFavorite : .detailMoreAddFavorite,
                            locale: locale
                        ),
                        systemImage: isFavorite ? "heart.fill" : "heart"
                    ),
                ]
                let collectionChildren: [TVActionPopoverItem] = {
                    let loadingTitle = AppLanguage.string(.collectionsAddToLoading, locale: locale)
                    guard let model = collectionsModel else {
                        return [TVActionPopoverItem(id: "col:loading", title: loadingTitle, isEnabled: false)]
                    }
                    if model.isLoading && !model.hasLoaded {
                        return [TVActionPopoverItem(id: "col:loading", title: loadingTitle, isEnabled: false)]
                    }
                    if !model.hasLoaded {
                        var rows: [TVActionPopoverItem] = []
                        if let error = model.loadErrorMessage ?? model.errorMessage {
                            rows.append(TVActionPopoverItem(id: "col:error", title: error, isEnabled: false))
                        }
                        rows.append(TVActionPopoverItem(id: "col:retry", title: AppLanguage.string(.commonRetry, locale: locale), systemImage: "arrow.clockwise"))
                        return rows
                    }
                    if model.entries.isEmpty {
                        return [
                            TVActionPopoverItem(
                                id: "col:empty",
                                title: AppLanguage.string(.collectionsAddToEmptyTv, locale: locale),
                                isEnabled: false
                            ),
                            TVActionPopoverItem(
                                id: "col:close",
                                title: AppLanguage.string(.commonBack, locale: locale),
                                systemImage: "chevron.left",
                                navigatesBack: true
                            ),
                        ]
                    }
                    var rows = model.entries.map { entry in
                        let isUnconfirmed = model.unconfirmedCollectionIds.contains(entry.id)
                        let systemImage: String = isUnconfirmed
                            ? "exclamationmark.triangle"
                            : (entry.containsItem == nil ? "folder.badge.plus" : "folder")
                        return TVActionPopoverItem(
                            id: "col:\(entry.id)",
                            title: entry.collection.name,
                            detail: entry.itemCount.map { count in
                                AppLanguage.string(
                                    .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
                                    locale: locale
                                )
                            },
                            systemImage: systemImage,
                            isSelected: !isUnconfirmed && entry.containsItem == true,
                            isEnabled: !model.busyCollectionIds.contains(entry.id) && !isUnconfirmed
                        )
                    }
                    if !model.unconfirmedCollectionIds.isEmpty && !model.isLoading {
                        rows.insert(
                            TVActionPopoverItem(id: "col:retry", title: AppLanguage.string(.commonRetry, locale: locale), systemImage: "arrow.clockwise"),
                            at: 0
                        )
                    }
                    return rows
                }()
                let emptyCollectionsHint: String? = {
                    guard let model = collectionsModel,
                          model.hasLoaded,
                          model.errorMessage == nil,
                          model.entries.isEmpty else { return nil }
                    return AppLanguage.string(.collectionsAddToEmptyTv, locale: locale)
                }()
                items.append(TVActionPopoverItem(
                    id: "add-to-collection-submenu",
                    title: AppLanguage.string(.collectionsAddToTitle, locale: locale),
                    detail: emptyCollectionsHint,
                    systemImage: "folder.badge.plus",
                    children: collectionChildren
                ))
                if WatchPartyEntry.isAvailable {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.watchParty.rawValue,
                        title: WatchPartyEntry.actionTitle,
                        systemImage: "person.3",
                        startsSection: true
                    ))
                }
                var startedUtilitySection = false
                if onTranslateDescription != nil {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.translate.rawValue,
                        title: AppLanguage.string(.detailMoreTranslate, locale: locale),
                        systemImage: MachineTranslation.symbol,
                        startsSection: !startedUtilitySection
                    ))
                    startedUtilitySection = true
                }
                if let isNotInterested, onToggleNotInterested != nil {
                    items.append(TVActionPopoverItem(
                        id: MoreAction.notInterested.rawValue,
                        title: AppLanguage.string(
                            isNotInterested ? .cardMenuShowInRecommendations : .cardMenuNotInterested,
                            locale: locale
                        ),
                        systemImage: isNotInterested ? "hand.thumbsup" : "hand.thumbsdown",
                        startsSection: !startedUtilitySection
                    ))
                }
                return items
            },
            onOpen: {
                if collectionsModel == nil || collectionsModel?.contentId != detail.contentId {
                    let model = AddToCollectionModel(contentId: detail.contentId)
                    collectionsModel = model
                    Task { await model.load() }
                } else if let model = collectionsModel, !model.isLoading, !model.isCreating, model.busyCollectionIds.isEmpty {
                    Task { await model.load() }
                }
            },
            onSelect: { item in
                if item.id == "col:close" {
                    return
                }
                if item.id == "col:retry" {
                    if let model = collectionsModel {
                        Task { await model.load() }
                    }
                    return
                }
                if item.id.hasPrefix("col:") {
                    let colId = String(item.id.dropFirst(4))
                    if let model = collectionsModel {
                        Task { await model.toggle(collectionId: colId) }
                    }
                    return
                }
                switch MoreAction(rawValue: item.id) {
                case .watchParty:
                    WatchPartyEntry.open(contentId: detail.contentId, title: detail.title, type: detail.type,
                        fileId: watchPartyFileId, libraryId: partyLibraryId,
                        preview: WatchPartySelectedItem(previewing: detail), router: partyRouter)
                case .favorite:
                    onToggleFavorite()
                case .watched:
                    onToggleWatched()
                case .translate:
                    onTranslateDescription?()
                case .notInterested:
                    onToggleNotInterested?()
                case .none:
                    break
                }
            }
        )
    }

    /// Nil also when the position was saved on another edition than the
    /// one shown: Play starts the shown one at 0.
    private var resumePositionSeconds: Double? {
        guard DetailVersionSelection.savedPositionIsInEdition(
            of: currentVersion, in: availableVersions, userData: detail.userData
        ) else { return nil }
        guard let pos = detail.userData?.positionSeconds, pos > 30 else { return nil }
        if let dur = detail.userData?.durationSeconds, dur > 0, pos >= dur - 5 {
            return nil
        }
        return pos
    }

    private var hasResumeProgress: Bool { resumePositionSeconds != nil }

    private var primaryPlayLabel: String {
        guard let pos = resumePositionSeconds else { return AppLanguage.string(.commonPlay, locale: locale) }
        return AppLanguage.string(.detailResumeAt(PlayerTimeFormatter.formatHMS(pos)), locale: locale)
    }

    private var similarSection: some View {
        // Header lives inside the rail so it disappears with the cards when
        // recommendations are disabled or empty.
        TVSimilarRail(
            contentId: detail.contentId,
            title: AppLanguage.string(.detailRelatedMovies, locale: locale),
            onSelect: onNavigateToItem,
            onFocusChange: centerOnFocus(ScrollSection.similar)
        )
        .tvDetailScrollAnchor(pageScroller, id: ScrollSection.similar)
    }

    // MARK: - Trailers & More

    private var trailersSection: some View {
        // Header lives inside the rail so it disappears with the cards when
        // the item has neither remote videos nor local extras.
        TVTrailersRail(
            entries: trailerEntries,
            onSelect: onSelectTrailer,
            focusScale: 1.0,
            onFocusChange: centerOnFocus(ScrollSection.trailers)
        )
        .tvDetailScrollAnchor(pageScroller, id: ScrollSection.trailers)
    }

    // MARK: - Cast

    @ViewBuilder
    private func castSection(cast: [CastMember]) -> some View {
        VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.detailCast, locale: locale))
            TVDetailCastRail(
                cast: cast,
                onTap: onPersonTap,
                onFocusChange: centerOnFocus(ScrollSection.cast)
            )
        }
        .tvDetailScrollAnchor(pageScroller, id: ScrollSection.cast)
    }

    // MARK: - Details section

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: TVDetailLayout.sectionHeaderSpacing) {
            TVSectionHeader(title: AppLanguage.string(.detailDetails, locale: locale))
            TVDetailFactsSection(detail: detail)
        }
    }

    // MARK: - Version data

    private var availableVersions: [FileVersion] {
        detail.versions ?? []
    }

    private var currentVersion: FileVersion? {
        DetailVersionSelection.displayVersion(
            versions: availableVersions,
            selectedFileId: selectedVersionFileId,
            lastFileId: detail.userData?.lastFileId,
            lastFileInProgress: detail.userData?.hasResumePoint ?? false,
            preferredQualityId: PlayerSettings.shared.connectionPreferredQuality,
            editionId: selectedEditionId,
            lastEditionKey: detail.userData?.lastEditionKey,
            variants: detail.playbackVariants
        )
    }

    /// The file a party starts from: the one the page shows once the viewer
    /// picked an edition or a version here, else the server's default.
    private var watchPartyFileId: Int? {
        selectedVersionFileId == nil && selectedEditionId == nil ? nil : currentVersion?.fileId
    }
}
#endif
