#if os(tvOS)
import SwiftUI

/// tvOS poster card on the cached Nuke renderer. `.nativeCard` uses the shared
/// card lift and outline; `.ring` uses a smaller scale to match the episode
/// and cast rails. The caption below highlights on focus.
struct TVMediaCard: View {
    @Environment(\.locale) private var locale
    let title: String
    let posterUrl: String
    var posterThumbhash: String? = nil
    var episodeWatchState: EpisodeWatchState? = nil
    var imageIsEpisodeStill: Bool? = nil
    /// Catalog type; picks the mark shown when the poster is missing.
    var mediaType: String? = nil
    var year: Int? = nil
    /// Optional second caption line rendered in place of the year (same
    /// type treatment) — e.g. "Book 3" on audiobook series rails.
    var subtitle: String? = nil
    var userState: MediaItemUserState? = nil
    /// Data for optional overlay badges. `nil` skips overlay rendering;
    /// callers without per-item OverlaySummary should leave it off.
    var overlayData: OverlayData? = nil
    let action: () -> Void
    /// Remote Play/Pause shortcut. When nil, the card does not intercept the
    /// command (used for non-playable containers such as series).
    var playAction: (() -> Void)? = nil
    /// Width of the poster. Defaults to the theme's standard poster size.
    /// Override with a smaller value in space-constrained grids (e.g. the
    /// Library tab where the alphabet rail forces cards to shrink).
    var cardWidth: CGFloat = SiloTheme.posterCardWidth
    var prefersDefaultFocus: Bool = false
    var defaultFocusNamespace: Namespace.ID? = nil
    /// Focus visual. `.nativeCard` uses the shared card lift and outline
    /// (library grids, search). `.ring` matches the smaller scale of the
    /// episode and cast rails so the detail-page "Recommended / More Like
    /// This" rail reads consistently with its neighbours.
    var focusTreatment: FocusTreatment = .nativeCard
    /// Optional external focus hook so a parent rail can make this card a
    /// `.defaultFocus` target on d-pad entry. The focusable element is the
    /// inner Button, so the binding is applied there — a `.focused` on the
    /// card's outer VStack silently no-ops. Mirrors `MediaCard.focusedItemId`.
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusContentId: String? = nil
    /// Catalog identity for the long-press favorite/watchlist menu.
    /// `nil` (or a nil `userState`) leaves the card without a menu.
    var contentId: String? = nil
    /// Which IDs the menu sends, for a card that can be a book.
    var identity: TitleIdentity? = nil
    /// Draws the card as this movie box set: its label, film count and
    /// watched progress over the poster. Leave `contentId` nil so the card
    /// has no title menu.
    var boxSet: CatalogBoxSet? = nil
    /// Outlines the poster and labels it THIS FILM: the movie whose page
    /// shows this card in its box set row. The focus ring replaces the
    /// outline while focused.
    var marksCurrentFilm = false
    var onUserStateChanged: ((MediaItemUserState) -> Void)? = nil

    enum FocusTreatment {
        case nativeCard
        case ring
    }

    @FocusState private var isFocused: Bool
    @State private var isMenuOpen = false
    @State private var personalState = MediaCardPersonalState()
    @EnvironmentObject private var overlayStore: OverlayPrefsStore
    @Environment(\.browseLibraryId) private var browseLibraryId

    private static let captionSpacing: CGFloat = 16

    /// Focus is in the card's long-press menu while that is open.
    private var showsFocus: Bool { isFocused || isMenuOpen }

    private var resolvedCardWidth: CGFloat { artworkSize.width }
    private var cardHeight: CGFloat { artworkSize.height }
    private var artworkSize: CGSize { Self.artworkSize(cardWidth: cardWidth) }

    /// How far the focused poster extends below its frame: half of what
    /// either style's scale adds.
    private var focusedPosterOverhang: CGFloat {
        switch focusTreatment {
        case .nativeCard: TVCardOutlineButtonStyle.focusedOverhang(forHeight: cardHeight)
        case .ring: (TVCardFocusButtonStyle().scale - 1) / 2 * cardHeight
        }
    }

    /// The size a card of `cardWidth` draws its artwork at, at the current
    /// card-size setting.
    static func artworkSize(cardWidth: CGFloat) -> CGSize {
        let width = cardWidth * UICustomizationPreferences.shared.cardPresentation.posterSize.scale
        return PosterShape.size(width: width)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.captionSpacing) {
            posterButton
                .mediaCardMenu(isOpen: $isMenuOpen, locale: locale) {
                    personalState.menuItems(
                        title: identity ?? contentId.map { TitleIdentity(type: mediaType ?? "", contentId: $0) },
                        libraryId: browseLibraryId,
                        userState: userState,
                        onApplied: onUserStateChanged
                    )
                }
                // Outside the button, which clips its label to the poster;
                // scaled with the focus lift so they stay above the poster.
                .background {
                    if boxSet != nil {
                        BoxSetCardSleeves(width: resolvedCardWidth)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .scaleEffect(showsFocus ? 1 + 2 * focusedPosterOverhang / cardHeight : 1)
                            .animation(.easeOut(duration: 0.2), value: showsFocus)
                    }
                }
            caption.tvCardCaptionFocus(
                isFocused: showsFocus,
                posterOverhang: focusedPosterOverhang,
                spacing: Self.captionSpacing
            )
        }
        .frame(width: resolvedCardWidth)
        .mediaActionFeedback(personalState.feedback)
        .onChange(of: userState) { _, _ in
            personalState.reset()
        }
    }

    private var isPlayed: Bool { personalState.isPlayed(userState) }

    private var hidesEpisodeStill: Bool {
        guard var state = episodeWatchState else { return false }
        state.played = isPlayed
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: state, isEpisodeStill: imageIsEpisodeStill)
    }

    @ViewBuilder
    private var posterButton: some View {
        switch focusTreatment {
        case .nativeCard:
            wired(Button(action: action) { posterImage }.buttonStyle(TVCardOutlineButtonStyle()))
        case .ring:
            // The ring is the focus cue; the style suppresses the system halo.
            wired(
                Button(action: action) {
                    posterImage.tvFocusRing(
                        isFocused: showsFocus,
                        cornerRadius: SiloTheme.cornerRadius
                    )
                }
                .buttonStyle(TVCardFocusButtonStyle(
                    unfocusedShadowOpacity: 0,
                    unfocusedShadowRadius: 0,
                    unfocusedShadowY: 0
                ))
            )
        }
    }

    /// Focus and accessibility wiring, attached directly to the styled
    /// Button: a `.focused` on a wrapping container silently no-ops.
    private func wired(_ button: some View) -> some View {
        button
            .focused($isFocused)
            .applyDefaultFocusIfNeeded(prefersDefaultFocus, namespace: defaultFocusNamespace)
            .tvFocused(focusBinding, equals: focusContentId)
            .applyPlayPauseAction(playAction)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityDescription)
            .accessibilityIdentifier((contentId ?? focusContentId).map { "card.\($0)" } ?? "card")
    }

    // MARK: - Subviews

    private var posterImage: some View {
        ZStack(alignment: .topTrailing) {
            AsyncImageView(
                url: posterUrl,
                thumbhash: posterThumbhash,
                targetSize: CGSize(width: resolvedCardWidth, height: cardHeight),
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(mediaType),
                showsWholeCover: mediaType.map(SiloMediaType.isBookOrAudiobook) ?? false
            )
            .episodeSpoilerBlur(hidesEpisodeStill)
            .frame(width: resolvedCardWidth, height: cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))

            CardOverlays(
                data: overlayStore.enabled ? overlayData : nil,
                played: isPlayed,
                episodesLeft: personalState.episodesLeft(userState),
                prefs: overlayStore.prefs,
                images: overlayStore.images
            )
            .frame(width: resolvedCardWidth, height: cardHeight)
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))

            if let boxSet {
                ZStack(alignment: .bottom) {
                    BoxSetCardBadges(boxSet: boxSet)
                    if let progress = boxSet.watchedProgress {
                        ProgressBar(value: progress, belowCornerLabel: true)
                    }
                }
                .frame(width: resolvedCardWidth, height: cardHeight)
                .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
            }

            if marksCurrentFilm {
                BoxSetCurrentFilmMarker(showsOutline: !showsFocus)
                    .frame(width: resolvedCardWidth, height: cardHeight)
            }
        }
        .frame(width: resolvedCardWidth, height: cardHeight)
    }

    private var secondLine: String? {
        subtitle ?? year.map { LocaleFormat.integer($0, locale: locale) }
    }

    private var caption: some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.siloPosterTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .tvCardTitleFocus(isFocused: showsFocus)
                .frame(width: resolvedCardWidth, alignment: .center)

            if let secondLine {
                Text(secondLine)
                    .font(.siloPosterMetadata)
                    .tvCardSubtitleFocus(isFocused: showsFocus)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: resolvedCardWidth, alignment: .center)
                    .clipped()
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: resolvedCardWidth, alignment: .center)
    }

    private var accessibilityDescription: String {
        if let boxSet { return boxSet.accessibilityLabel(locale: locale) }
        var components = [title]
        if let secondLine {
            components.append(secondLine)
        }
        if isPlayed {
            components.append(AppLanguage.string(.shellCardWatched))
        }
        if marksCurrentFilm {
            components.append(AppLanguage.string(.shellCardThisFilm))
        }
        return components.joined(separator: ", ")
    }
}
#endif
