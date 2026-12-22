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

    #endif

    var body: some View {
        cardBody.mediaActionFeedback(personalState.feedback)
    }

    private var cardBody: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: Self.captionSpacing) {
            thumbnailButton

            TVMediaCardCaption(
                title: displayTitle,
                secondLine: subtitleLine,
                cardWidth: cardWidth,
                cardHeight: cardHeight,
                focusedItemId: focusedItemId,
                itemId: item.contentId,
                standaloneFocused: $standaloneFocused,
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
        withMenu(iosButton)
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
        guard item.userState != nil else { return nil }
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
        let artwork = Self.artwork(for: item)
        let barProgress = showProgress ? item.cardProgress : nil
        return ZStack(alignment: .bottomLeading) {
            AsyncImageView(
                url: artwork.url,
                thumbhash: artwork.thumbhash,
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

            CardOverlays(
                data: overlayStore.enabled ? resolvedOverlayData : nil,
                played: isPlayed,
                prefs: overlayStore.prefs,
                variant: .wide,
                images: overlayStore.images
            )
            .frame(width: cardWidth, height: cardHeight)
            .clipShape(shape)

            // Progress bar (resume)
            if let p = barProgress, p > 0 {
                ProgressBar(value: p)
                    .frame(width: cardWidth, height: cardHeight)
            }

            #if !os(tvOS)
            DownloadedBadgeOverlay(contentId: item.contentId, padding: 6, clearsProgressBar: (barProgress ?? 0) > 0)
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

    #if os(tvOS)
    @ViewBuilder
    private var thumbnailButton: some View {
        let button = Button(action: action) {
            thumbnail
        }
        .buttonStyle(TVCardOutlineButtonStyle())
        .applyCardFocus(
            focusedItemId,
            itemId: item.contentId,
            standaloneBinding: $standaloneFocused
        )
        .applyPlayPauseAction(playAction)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityDescription)

        if AppleDecodeCapabilities.isAppleTVHD {
            // The button style already marks focus. Reading the row's focus
            // here for a second shadow rebuilt every thumbnail and its menu.
            withMenu(button)
        } else {
            let focused = focusedItemId.map { $0.wrappedValue == item.contentId } ?? standaloneFocused
            withMenu(button
                .modifier(TVStillShadow(focused: focused, url: hidesStill ? nil : Self.imageURL(for: item)))
                .animation(.easeOut(duration: SiloTheme.fastDuration), value: focused))
        }
    }
    #endif

    @Environment(\.watchPartyCardRemoval) private var watchPartyCardRemoval

    private func withMenu(_ button: some View) -> some View {
        let partyRemoval = watchPartyCardRemoval?(item.contentId, true)
        return button.mediaCardMenu(
            hasStateActions: item.userState != nil || onSetWatched != nil,
            playTitle: contextPlayTitle,
            play: playAction,
            detailTitle: contextDetailTitle,
            openDetail: onOpenContextDetail,
            removalTitle: partyRemoval == nil ? HomeDismissal.menuTitle(for: item) : .watchPartyNextHide,
            remove: partyRemoval ?? onRemoveFromContinueWatching
        ) {
            #if os(tvOS)
            // The TV episode menu has neither collection nor Not interested actions.
            let add: (() -> Void)? = nil
            let type: String? = nil
            #else
            let add: (() -> Void)? = addToCollectionTargetId != nil ? { isShowingAddToCollection = true } : nil
            let type = item.type
            #endif
            return personalState.menuItems(
                contentId: item.contentId,
                userState: item.userState,
                mediaType: type,
                allowsWatched: !item.isAudiobook,
                seriesId: item.seriesId,
                onSetWatched: onSetWatched,
                onAddToCollection: add
            )
        }
    }
}

#if os(tvOS)
/// The image and its cache entry can have different lifetimes. Follow the
/// artwork actually on screen, even if it is evicted while the row is mounted.
private struct TVStillShadow: ViewModifier {
    let focused: Bool
    let url: String?
    @State private var opaqueURL: String?

    func body(content: Content) -> some View {
        content
            .modifier(TVThumbnailShadow(focus: focused ? 1 : 0, opaque: url != nil && opaqueURL == url))
            .onPreferenceChange(TVOpaqueArtworkKey.self) { opaqueURL = $0 }
    }
}

/// Use the original shadow throughout the lift and return. At rest an opaque
/// still has a fixed outline, so scrolling can reuse one shadow without
/// compositing the whole button and its overlays again on every frame.
struct TVThumbnailShadow: ViewModifier, Animatable {
    var focus: Double
    let opaque: Bool

    nonisolated var animatableData: Double {
        get { focus }
        set { focus = newValue }
    }

    func body(content: Content) -> some View {
        let shadow = opaque && focus == 0 ? Self.restingShadow : nil
        content
            .shadow(
                color: .black.opacity(shadow == nil ? 0.2 + 0.3 * focus : 0),
                radius: 8 + 12 * focus,
                y: 4 + 6 * focus
            )
            .background {
                if let shadow {
                    shadow
                        .padding(-Self.padding)
                        .allowsHitTesting(false)
                        .accessibilityRepresentation { EmptyView() }
                }
            }
    }

    private static let padding: CGFloat = 40

    static let restingShadow: Image? = {
        // Leave room for the blur outside the card and stretch only the
        // straight sections, keeping the continuous corners intact.
        let side: CGFloat = 128
        let edge = padding + side / 2 - SiloTheme.stillCornerRadius
        let canvas = Canvas { context, size in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: padding, dy: padding)
            let shape = RoundedRectangle(cornerRadius: SiloTheme.stillCornerRadius, style: .continuous)
            context.addFilter(.shadow(color: .black.opacity(0.2), radius: 8, y: 4, options: .shadowOnly))
            context.fill(shape.path(in: rect), with: .color(.black))
        }
        let extent = side + 2 * padding
        let renderer = ImageRenderer(content: canvas.frame(width: extent, height: extent))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return nil }
        return Image(decorative: image, scale: renderer.scale)
            .resizable(capInsets: EdgeInsets(top: edge, leading: edge, bottom: edge, trailing: edge))
    }()
}
#endif
