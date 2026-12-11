import SwiftUI

/// Horizontal (16:9) media card for episode and resume content — used in
/// "Next Up", "Continue Watching", etc.
///
/// Shows the episode still / backdrop, series title, and episode metadata.
/// Episode numbering stays in accessibility and detail metadata rather than
/// being drawn over the artwork.
/// On tvOS the image sits inside an outlined card button for its focus lift and
/// a FocusState binding drives the title highlight.
struct EpisodeThumbCard: View {
    let item: SectionItem
    var showProgress: Bool = false
    let action: () -> Void
    /// Some hosts use thumbnail taps for an immediate action rather than
    /// opening detail. Player "On Deck" is the concrete case: selecting a
    /// card must start that episode. Ordinary Home and browse thumbnails keep
    /// the source-aware detail-card presentation.
    var usesProvidedTapAction: Bool = false
    /// tvOS-only shortcut invoked by the remote's Play/Pause button while
    /// this card owns focus. Select continues to invoke `action`.
    var playAction: (() -> Void)? = nil
    /// tvOS-only: parent row's focus tracking binding. See
    /// `MediaCard.focusedItemId` for the contract.
    var focusedItemId: FocusState<String?>.Binding? = nil
    var contextPlayTitle: String? = nil
    var contextDetailTitle: String? = nil
    var onOpenContextDetail: (() -> Void)? = nil
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onSetWatched: ((Bool) async -> Bool)? = nil
    /// tvOS: loads the version saved with the card's progress and shows its
    /// format pills (`TVContinueWatchingPlaybackMetadataStore`).
    var showsSavedPlaybackMetadata = false
    /// Unscaled card width; nil keeps `SiloTheme.thumbnailCardWidth`. The
    /// Poster Size setting scales either one.
    var baseCardWidth: CGFloat? = nil

    var opensContinueWatching = false

    @Environment(\.browseLibraryId) private var browseLibraryId
    @Environment(\.locale) private var locale
    @State private var personalState = MediaCardPersonalState()
    @State private var zoomSourceID = UUID()
    @EnvironmentObject private var overlayStore: OverlayPrefsStore
    #if os(tvOS)
    @State private var continueWatchingMetadata = TVContinueWatchingPlaybackMetadataStore.shared
    #endif
    #if !os(tvOS)
    @Environment(AppRouter.self) private var router
    @Environment(\.allowsDirectPlayback) private var allowsDirectPlayback
    @State private var isShowingAddToCollection = false

    private var showsPlayBadge: Bool {
        !usesProvidedTapAction && allowsDirectPlayback
    }
    #endif

    private var cardWidth: CGFloat { Self.artworkSize(baseWidth: baseCardWidth).width }
    private var cardHeight: CGFloat { Self.artworkSize(baseWidth: baseCardWidth).height }

    /// The size the card draws its still at, at the current card-size setting.
    static func artworkSize(baseWidth: CGFloat? = nil) -> CGSize {
        let base = baseWidth ?? SiloTheme.thumbnailCardWidth
        let width = base * UICustomizationPreferences.shared.cardPresentation.posterSize.scale
        #if os(tvOS)
        let height = width * (SiloTheme.thumbnailCardHeight / SiloTheme.thumbnailCardWidth)
        #else
        let height = (width * 9 / 16).rounded()
        #endif
        return CGSize(width: width, height: height)
    }

    #if os(tvOS)
    private static let captionSpacing: CGFloat = 14

    @FocusState private var standaloneFocused: Bool

    private var isFocused: Bool {
        guard let focusedItemId else { return standaloneFocused }
        return focusedItemId.wrappedValue == item.contentId
    }
    #endif

    var body: some View {
        cardBody.mediaActionFeedback(personalState.feedback)
    }

    private var cardBody: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: Self.captionSpacing) {
            thumbnailButton

            VStack(alignment: .leading, spacing: 4) {
                Text(displayTitle)
                    .font(.siloPosterTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .tvCardTitleFocus(isFocused: isFocused)
                    .frame(width: cardWidth, alignment: .leading)

                if let subtitle = subtitleLine {
                    Text(subtitle)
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
                spacing: Self.captionSpacing
            )
        }
        .frame(width: cardWidth)
        .focusSection()
        .onChange(of: item.userState) { _, _ in
            personalState.reset()
        }
        .task(id: continueWatchingMetadataTaskId) {
            guard showsSavedPlaybackMetadata else { return }
            _ = await continueWatchingMetadata.load(item: item, libraryId: browseLibraryId)
        }
        #else
        Group {
            if hasContextActions {
                iosButton.contextMenu {
                    contextActions
                }
            } else {
                iosButton
            }
        }
        .onChange(of: item.userState) { _, _ in
            personalState.reset()
        }
        .frame(width: cardWidth)
        #endif
    }

    #if !os(tvOS)
    private var iosButton: some View {
        Button {
            if usesProvidedTapAction {
                action()
            } else if opensContinueWatching {
                router.presentContinueWatchingDetail(for: item, libraryId: browseLibraryId, zoomSourceID: zoomSourceID)
            } else {
                DetailSeedStore.offer(.section(item), opening: item.contentId)
                router.presentItemDetail(contentId: item.contentId, libraryId: browseLibraryId, zoomSourceID: zoomSourceID)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                thumbnail.detailZoomSource(zoomSourceID)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.siloCardTitle)
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(1)
                    Text(subtitleLine ?? "")
                        .font(.siloCardMetadata)
                        .foregroundStyle(Color.siloSecondaryText)
                        .monospacedDigit()
                        .lineLimit(1, reservesSpace: true)
                        .accessibilityHidden(subtitleLine == nil)

                    let caption = resumeCaption
                    if reservesResumeCaption || caption != nil {
                        // Use a real caption to reserve its scaled line height.
                        // Empty text is shorter at accessibility sizes.
                        Text(caption ?? AppLanguage.string(.homeTimeLeft("0m"), locale: locale))
                            .font(.siloCardMetadata)
                            .foregroundStyle(Color.siloSecondaryText)
                            .lineLimit(1)
                            .opacity(caption == nil ? 0 : 1)
                            .accessibilityHidden(caption == nil)
                    }
                }
            }
            .frame(width: cardWidth, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)
        .accessibilityActions {
            if allowsDirectPlayback, SiloMediaType.isDirectlyPlayable(item.type) {
                Button(action: playItem) { Text(playActionName) }
            }
        }
        .overlay(alignment: .top) {
            if showsPlayBadge {
                Group {
                    if SiloMediaType.isDirectlyPlayable(item.type) {
                        Button(action: playItem) { playBadge }
                            .buttonStyle(.plain)
                            .accessibilityHidden(true)
                    } else {
                        playBadge.allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(height: cardHeight)
            }
        }
        .sheet(isPresented: $isShowingAddToCollection) {
            if let addToCollectionTargetId {
                IOSAddToCollectionSheet(contentId: addToCollectionTargetId, itemTitle: displayTitle)
            }
        }
    }

    private var playBadge: some View {
        Image(systemName: "play.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 36, height: 36)
            .background(Circle().fill(.black.opacity(0.32)))
            .overlay(Circle().stroke(.white.opacity(0.38), lineWidth: 0.75))
    }

    private var playActionName: LocalizedStringResource {
        (item.positionSeconds ?? 0) > 0 ? .cardMenuResume : .cardMenuPlay
    }

    private func playItem() {
        let settings = EpisodeSpoilerPreferences.shared.settings
        let state = EpisodeWatchState(sectionItem: item, playedOverride: isPlayed)
        let hidePoster = item.isEpisodeItem && settings.hidesImage(for: state, isEpisodeStill: item.posterIsEpisodeStill)
        let hideBackdrop = item.isEpisodeItem && settings.hidesImage(for: state, isEpisodeStill: item.backdropIsEpisodeStill)
        router.presentPlayer(
            contentId: item.contentId,
            libraryId: browseLibraryId,
            resumePosition: item.positionSeconds,
            prefersLastUsedVersion: opensContinueWatching,
            posterURL: hidePoster ? nil : item.posterUrl,
            backdropURL: hideBackdrop ? nil : item.backdropUrl
        )
    }

    private var resumeCaption: String? {
        showProgress ? HomeFeedMeta.resumeCaption(for: item, locale: locale) : nil
    }

    private var reservesResumeCaption: Bool {
        #if os(iOS)
        opensContinueWatching
        #else
        false
        #endif
    }

    private var addToCollectionTargetId: String? {
        guard hasPersonalActions else { return nil }
        return item.isEpisodeItem ? item.seriesId : item.contentId
    }
    #endif

    // MARK: - Thumbnail

    private var thumbnailPlaceholderSymbol: String? {
        #if !os(tvOS)
        if showsPlayBadge { return nil }
        #endif
        return ArtworkPlaceholderSymbol.forMediaType(item.type)
    }

    private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: SiloTheme.stillCornerRadius, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
            AsyncImageView(
                url: imageUrl,
                thumbhash: Self.artwork(for: item).thumbhash,
                targetSize: CGSize(width: cardWidth, height: cardHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: thumbnailPlaceholderSymbol
            )
            .frame(width: cardWidth, height: cardHeight)
            .episodeSpoilerBlur(hidesStill)
            .clipped()

            #if !os(tvOS)
            // Scrim keeps the play badge, overlays, and progress rail legible over bright stills.
            LinearGradient(
                colors: [.clear, .black.opacity(0.55)],
                startPoint: .center,
                endPoint: .bottom
            )
            .frame(height: cardHeight * 0.6)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .allowsHitTesting(false)
            #endif

            // Server / user-customized overlay badges. `wide` variant
            // gives the bottom corners enough headroom for the progress bar.
            if overlayStore.enabled {
                CardOverlays(
                    data: resolvedOverlayData,
                    prefs: overlayStore.prefs,
                    variant: .wide,
                    images: overlayStore.images
                )
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(shape)
            }

            // Progress bar (resume)
            if let p = barProgress {
                ProgressBar(value: p)
                    .frame(width: cardWidth, height: cardHeight)
            }

            // Unified emerald watched check across all poster and still cards.
            CardWatchStatus(
                played: isPlayed,
                episodesLeft: nil,
                cardWidth: cardWidth
            )

            #if !os(tvOS)
            DownloadedBadgeOverlay(contentId: item.contentId, padding: badgeInset, clearsProgressBar: barProgress != nil)
            #endif
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(shape)
        #if !os(tvOS)
        .overlay(shape.stroke(SiloTheme.cardBorderColor, lineWidth: SiloTheme.cardBorderWidth))
        #endif
    }

    private var isPlayed: Bool { personalState.isPlayed(item.userState) }

    private var resolvedOverlayData: OverlayData {
        #if os(tvOS)
        if showsSavedPlaybackMetadata,
           let presentation = continueWatchingMetadata.presentation(for: item.contentId, libraryId: browseLibraryId) {
            return presentation.overlayData
        }
        #endif
        return OverlayData.from(item)
    }

    private var continueWatchingMetadataTaskId: String {
        "\(CacheKey.itemDetail(item.contentId, libraryId: browseLibraryId))#\(item.progressUpdatedAt ?? "")#\(showsSavedPlaybackMetadata)"
    }

    // MARK: - Derived data

    /// Prefer backdrop/still artwork; fall back to poster.
    private var imageUrl: String { Self.imageURL(for: item) }

    /// The still a card shows: the backdrop, else the poster.
    static func imageURL(for item: SectionItem) -> String { artwork(for: item).url }

    private static func artwork(for item: SectionItem) -> (url: String, thumbhash: String?) {
        if let backdrop = item.backdropUrl, !backdrop.isEmpty {
            return (backdrop, item.backdropThumbhash)
        }
        return (item.posterUrl ?? "", item.posterThumbhash)
    }

    /// Protect the selected episode still while preserving fallback artwork.
    private var hidesStill: Bool {
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: item, playedOverride: isPlayed)
    }

    /// Series title for episodes, otherwise the item title.
    private var displayTitle: String {
        item.seriesTitle ?? item.title
    }

    /// Secondary line — "S01E02 · Pilot" for episodes, otherwise the year,
    /// or the years a series ran.
    private var subtitleLine: String? {
        if let episodeLine = EpisodeCardCaption.line(for: item, locale: locale) {
            return episodeLine
        }
        if item.seriesTitle != nil {
            return item.title
        }
        return CardYears.caption(for: item, locale: locale)
    }

    private var accessibilityDescription: String {
        var components = [displayTitle]
        if let episodeAccessibilityLabel {
            components.append(episodeAccessibilityLabel)
        } else if let subtitleLine {
            components.append(subtitleLine)
        }
        #if !os(tvOS)
        if let resumeCaption { components.append(resumeCaption) }
        #endif
        if isPlayed {
            components.append(AppLanguage.string(.shellCardWatched, locale: locale))
        }
        return components.joined(separator: ", ")
    }

    private var episodeAccessibilityLabel: String? {
        EpisodeCardCaption.accessibilityLabel(for: item, locale: locale)
    }

    /// The progress the card draws a bar for, if any.
    private var barProgress: Double? {
        guard showProgress, let p = progressValue, p > 0 else { return nil }
        return p
    }

    private var progressValue: Double? {
        // Watched items store position 0 server-side (the watched latch and
        // the resume point are independent), so a nonzero position is always
        // a live resume point — including a rewatch of a played item.
        guard let pos = item.positionSeconds,
              let dur = item.durationSeconds,
              dur > 0, pos > 0 else { return nil }
        return pos / dur
    }

    // MARK: - Metrics

    private var badgeInset: CGFloat {
        #if os(tvOS)
        return 14
        #else
        return 6
        #endif
    }

    #if os(tvOS)
    @ViewBuilder
    private var thumbnailButton: some View {
        let button = Button(action: action) {
            thumbnail
        }
        .buttonStyle(TVCardOutlineButtonStyle())
        .applyEpisodeFocus(
            focusedItemId,
            itemId: item.contentId,
            standaloneBinding: $standaloneFocused
        )
        .shadow(
            color: .black.opacity(isFocused ? 0.5 : 0.2),
            radius: isFocused ? 20 : 8,
            y: isFocused ? 10 : 4
        )
        .animation(.easeOut(duration: SiloTheme.fastDuration), value: isFocused)
        .applyEpisodePlayPauseAction(playAction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)

        thumbnailButtonWithContext(button)
    }

    @ViewBuilder
    private func thumbnailButtonWithContext<ButtonContent: View>(_ button: ButtonContent) -> some View {
        if hasContextActions {
            button.contextMenu {
                contextActions
            }
        } else {
            button
        }
    }
    #endif

    private var hasContextActions: Bool {
        (contextPlayTitle != nil && playAction != nil)
            || onOpenContextDetail != nil
            || canSetWatched
            || hasPersonalActions
            || onRemoveFromContinueWatching != nil
    }

    @ViewBuilder
    private var contextActions: some View {
        if let contextPlayTitle, let playAction {
            Button(action: playAction) {
                Label(contextPlayTitle, systemImage: "play.fill")
            }
        }

        if let contextDetailTitle, let onOpenContextDetail {
            Button(action: onOpenContextDetail) {
                Label(contextDetailTitle, systemImage: "info.circle")
            }
        }

        #if !os(tvOS)
        let onAddToCollection: (() -> Void)? = addToCollectionTargetId != nil ? { isShowingAddToCollection = true } : nil
        let offersNotInterested = hasPersonalActions && MediaCardPersonalState.offersNotInterested(type: item.type, item.userState)
        let onToggleNotInterested: (() -> Void)? = offersNotInterested
            ? { personalState.toggleNotInterested(contentId: item.contentId, from: item.userState) } : nil
        #else
        let onAddToCollection: (() -> Void)? = nil
        let onToggleNotInterested: (() -> Void)? = nil
        #endif
        MediaStateMenuItems(
            isWatched: isPlayed,
            isFavorite: isFavorite,
            inWatchlist: inWatchlist,
            isNotInterested: personalState.isNotInterested(item.userState),
            isUpdating: personalState.feedback.isUpdating,
            onToggleWatched: canSetWatched ? toggleWatched : nil,
            onToggleFavorite: hasPersonalActions ? toggleFavorite : nil,
            onToggleWatchlist: hasPersonalActions ? toggleWatchlist : nil,
            onToggleNotInterested: onToggleNotInterested,
            onAddToCollection: onAddToCollection
        )

        if let onRemoveFromContinueWatching {
            Button(role: .destructive) {
                onRemoveFromContinueWatching()
            } label: {
                Label(HomeDismissal.menuTitle(for: item), systemImage: "xmark.circle")
            }
        }
    }
    private var hasPersonalActions: Bool { item.userState != nil }
    private var isFavorite: Bool { personalState.isFavorite(item.userState) }
    private var inWatchlist: Bool { personalState.inWatchlist(item.userState) }

    private var canSetWatched: Bool {
        onSetWatched != nil || (hasPersonalActions && !item.isAudiobook)
    }

    private func toggleWatched() {
        let write: MediaCardPersonalState.WatchedWrite = onSetWatched.map { .host($0) }
            ?? .catalog(contentId: item.contentId, seriesId: item.seriesId)
        personalState.toggleWatched(from: item.userState, via: write)
    }

    private func toggleFavorite() {
        personalState.toggleFavorite(contentId: item.contentId, from: item.userState)
    }

    private func toggleWatchlist() {
        personalState.toggleWatchlist(contentId: item.contentId, from: item.userState)
    }
}

#if os(tvOS)
private extension View {
    @ViewBuilder
    func applyEpisodePlayPauseAction(_ action: (() -> Void)?) -> some View {
        if let action {
            self.onPlayPauseCommand(perform: action)
        } else {
            self
        }
    }

    /// A card must have one focus binding. Inside a managed row, that binding
    /// is the row's item ID; standalone usage falls back to a local Boolean.
    @ViewBuilder
    func applyEpisodeFocus(
        _ binding: FocusState<String?>.Binding?,
        itemId: String,
        standaloneBinding: FocusState<Bool>.Binding
    ) -> some View {
        if let binding {
            self.focused(binding, equals: itemId)
        } else {
            self.focused(standaloneBinding)
        }
    }
}
#endif
