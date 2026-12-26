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
    var aspect: MediaCardAspect = .poster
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

    /// Focus is in the card's long-press menu while that is open.
    private var showsFocus: Bool { isFocused || isMenuOpen }

    /// The size a card of `cardWidth` draws its artwork at, at the current
    /// card-size setting.
    static func artworkSize(cardWidth: CGFloat, aspect: MediaCardAspect) -> CGSize {
        let width = cardWidth * UICustomizationPreferences.shared.cardPresentation.posterSize.scale
        return aspect.artworkSize(width: width)
    }

    var body: some View {
        face.card(poster: posterButton
            .mediaCardMenu(isOpen: $isMenuOpen, locale: locale) {
                personalState.menuItems(
                    contentId: contentId,
                    userState: userState,
                    mediaType: mediaType,
                    allowsWatched: aspect != .square,
                    onApplied: onUserStateChanged
                )
            }
        )
        .mediaActionFeedback(personalState.feedback)
        .onChange(of: userState) { _, _ in
            personalState.reset()
        }
    }

    private var face: TVMediaCardFace {
        TVMediaCardFace(
            title: title,
            posterUrl: posterUrl,
            posterThumbhash: posterThumbhash,
            episodeWatchState: episodeWatchState,
            imageIsEpisodeStill: imageIsEpisodeStill,
            mediaType: mediaType,
            secondLine: secondLine,
            overlayData: overlayData,
            isPlayed: isPlayed,
            episodesLeft: personalState.episodesLeft(userState),
            size: Self.artworkSize(cardWidth: cardWidth, aspect: aspect),
            focusTreatment: focusTreatment,
            boxSet: boxSet,
            marksCurrentFilm: marksCurrentFilm,
            showsFocus: showsFocus
        )
    }

    private var secondLine: String? {
        subtitle ?? year.map { LocaleFormat.integer($0, locale: locale) }
    }

    private var isPlayed: Bool { personalState.isPlayed(userState) }

    @ViewBuilder
    private var posterButton: some View {
        switch focusTreatment {
        case .nativeCard:
            wired(Button(action: action) { TVMediaCardPoster(face: face) }.buttonStyle(TVCardOutlineButtonStyle()))
        case .ring:
            // The ring is the focus cue; the style suppresses the system halo.
            wired(
                Button(action: action) {
                    TVMediaCardPoster(face: face).tvFocusRing(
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

    private var accessibilityDescription: String {
        Self.accessibilityLabel(
            title: title, secondLine: secondLine, isPlayed: isPlayed, boxSet: boxSet,
            marksCurrentFilm: marksCurrentFilm, locale: locale
        )
    }

    static func accessibilityLabel(
        title: String, secondLine: String?, isPlayed: Bool, boxSet: CatalogBoxSet?,
        marksCurrentFilm: Bool = false, locale: Locale
    ) -> String {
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

/// What a `TVMediaCard` looks like, without what makes it a button. A
/// `TVCardGrid` draws its cells with it.
struct TVMediaCardFace: View {
    let title: String
    let posterUrl: String
    var posterThumbhash: String? = nil
    var episodeWatchState: EpisodeWatchState? = nil
    var imageIsEpisodeStill: Bool? = nil
    var mediaType: String? = nil
    var secondLine: String? = nil
    var overlayData: OverlayData? = nil
    var isPlayed = false
    var episodesLeft: Int? = nil
    /// The artwork's size at the current card-size setting.
    let size: CGSize
    var focusTreatment: TVMediaCard.FocusTreatment = .nativeCard
    var boxSet: CatalogBoxSet? = nil
    var marksCurrentFilm = false
    /// The card has focus, or its menu does.
    var showsFocus = false
    var isPressed = false

    static let captionSpacing: CGFloat = 16

    var body: some View {
        card(poster: TVMediaCardPoster(face: self).modifier(TVCardOutlineModifier(isFocused: showsFocus, isPressed: isPressed)))
    }

    /// The caption and the sleeves around `poster`, a `TVMediaCardPoster` in
    /// whatever takes focus.
    func card(poster: some View) -> some View {
        VStack(alignment: .leading, spacing: Self.captionSpacing) {
            poster
                // Outside the button, which clips its label to the poster;
                // scaled with the focus lift so they stay above the poster.
                .background {
                    if boxSet != nil {
                        BoxSetCardSleeves(width: size.width)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .scaleEffect(showsFocus ? 1 + 2 * focusedPosterOverhang / size.height : 1)
                            .animation(.easeOut(duration: 0.2), value: showsFocus)
                    }
                }
            caption.tvCardCaptionFocus(
                isFocused: showsFocus,
                posterOverhang: focusedPosterOverhang,
                spacing: Self.captionSpacing
            )
        }
        .frame(width: size.width)
    }

    /// How far the focused poster extends below its frame: half of what
    /// either style's scale adds.
    private var focusedPosterOverhang: CGFloat {
        switch focusTreatment {
        case .nativeCard: TVCardOutlineButtonStyle.focusedOverhang(forHeight: size.height)
        case .ring: (TVCardFocusButtonStyle().scale - 1) / 2 * size.height
        }
    }

    private var caption: some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.siloPosterTitle)
                .lineLimit(1)
                .truncationMode(.tail)
                .tvCardTitleFocus(isFocused: showsFocus)
                .frame(width: size.width, alignment: .center)

            if let secondLine {
                Text(secondLine)
                    .font(.siloPosterMetadata)
                    .tvCardSubtitleFocus(isFocused: showsFocus)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: size.width, alignment: .center)
                    .clipped()
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: size.width, alignment: .center)
    }
}

/// The artwork of a card with what is drawn on it.
struct TVMediaCardPoster: View {
    let face: TVMediaCardFace

    @EnvironmentObject private var overlayStore: OverlayPrefsStore

    var body: some View {
        ZStack(alignment: .topTrailing) {
            AsyncImageView(
                url: face.posterUrl,
                thumbhash: face.posterThumbhash,
                targetSize: face.size,
                contentMode: .fill,
                placeholderStyle: .artwork,
                placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(face.mediaType)
            )
            .episodeSpoilerBlur(hidesEpisodeStill)
            .frame(width: face.size.width, height: face.size.height)
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))

            CardOverlays(
                data: overlayStore.enabled ? face.overlayData : nil,
                played: face.isPlayed,
                episodesLeft: face.episodesLeft,
                prefs: overlayStore.prefs,
                images: overlayStore.images
            )
            .frame(width: face.size.width, height: face.size.height)
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))

            if let boxSet = face.boxSet {
                ZStack(alignment: .bottom) {
                    BoxSetCardBadges(boxSet: boxSet)
                    if let progress = boxSet.watchedProgress {
                        ProgressBar(value: progress, belowCornerLabel: true)
                    }
                }
                .frame(width: face.size.width, height: face.size.height)
                .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cornerRadius))
            }

            if face.marksCurrentFilm {
                BoxSetCurrentFilmMarker(showsOutline: !face.showsFocus)
                    .frame(width: face.size.width, height: face.size.height)
            }
        }
        .frame(width: face.size.width, height: face.size.height)
    }

    private var hidesEpisodeStill: Bool {
        guard var state = face.episodeWatchState else { return false }
        state.played = face.isPlayed
        return EpisodeSpoilerPreferences.shared.settings.hidesImage(for: state, isEpisodeStill: face.imageIsEpisodeStill)
    }
}
#endif
