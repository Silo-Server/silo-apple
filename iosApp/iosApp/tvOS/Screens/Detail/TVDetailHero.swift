#if os(tvOS)
import SwiftUI
import Nuke
import NukeUI

/// Shared 1920×1080 detail metrics. These are deliberately separate from the
/// root Skyline metrics: the detail experience has its own approved rhythm,
/// while Home and Browse keep their existing layout untouched.
enum TVDetailLayout {
    static let horizontalInset: CGFloat = 100
    static let heroHeight: CGFloat = 690
    /// Shared title baseline for every detail page. Sits low enough that the
    /// first rail below the 690pt hero bottoms out just above the safe area.
    static let heroTopInset: CGFloat = 116
    static let heroContentWidth: CGFloat = 1_080
    /// The 76pt action button, its 2pt top padding, and room below for its
    /// focus scale and shadow.
    static let heroActionFootprint: CGFloat = 98
    static let bodySectionSpacing: CGFloat = 64
    static let sectionHeaderSpacing: CGFloat = 14
    static let pageBottomPadding: CGFloat = 140

    /// At the Large card size the Series episode rail's two-line caption runs
    /// past the bottom of the pinned first screen, so the Series hero gives up
    /// this much of its empty top inset and the season row and rail move up.
    static func seriesHeroLift(for posterSize: CardPosterSize) -> CGFloat {
        posterSize == .large ? 32 : 0
    }
}

/// Fully opaque page surface sampled from the title artwork. The base tint is
/// composited over black, so the art's fade blends into the same dim tint as
/// before; the accent and shadow washes from the root landings carry Home's
/// colors around it. Artwork itself lives inside the scrolling hero and
/// therefore leaves the screen naturally as the viewer moves down.
struct TVDetailPageSurface<Content: View>: View {
    let backdropURL: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            TVDetailPageBackground(backdropURL: backdropURL)
            content()
        }
        .ignoresSafeArea()
    }
}

/// Palette sampling can finish after the page appears. Only the background
/// needs to update when the colors arrive.
private struct TVDetailPageBackground: View {
    let backdropURL: String?

    private static var fallbackTints: HeroBackdropPalette.Tints {
        .flat(Color.siloDefaultHeroTint)
    }

    @State private var sampledTints = Self.fallbackTints

    var body: some View {
        ZStack {
            Color.black
            sampledTints.base.opacity(0.42)
            if !AppleDecodeCapabilities.isAppleTVHD {
                TVBackdropTintWash(tints: sampledTints)
            }
        }
        .task(id: backdropURL) {
            guard let rawURL = backdropURL,
                  let url = URL(string: rawURL) else {
                sampledTints = Self.fallbackTints
                return
            }

            if let cached = HeroBackdropPalette.cachedTints(for: url) {
                sampledTints = cached
                return
            }
            if let tints = await HeroBackdropPalette.tints(for: url, backdrop: PosterImageCache.heroBackdropRequest(for: url)),
               !Task.isCancelled {
                sampledTints = tints
            }
        }
    }
}

/// Full-bleed detail hero: backdrop on the right, and a left editorial column
/// (eyebrow, title or logo, facts + ratings + genres, synopsis, credit,
/// playback readout) above the action row. Sized so the first rail peeks
/// below the fold.
struct TVDetailHero<Actions: View, BelowSynopsis: View>: View {
    let title: String
    let logoUrl: String?
    let backdropUrl: String?
    let backdropThumbhash: String?
    /// Optional short editorial line placed in a capsule above the title
    /// (e.g. "New Episode Friday", "Continuing Series"). Hidden when nil.
    let eyebrow: String?
    /// Source/genre labels shown under the title. Optional outlined rating
    /// and advisory-age chips lead the metadata, followed by dot-separated text.
    let sourceTokens: [String]
    let ratingChip: String?
    var overlayData: OverlayData? = nil
    /// Short description shown in the hero. Clamped to 3 lines.
    let overview: String?
    /// On-view translation status drawn inside the synopsis block.
    var synopsisStatus: DescriptionTranslationStatus? = nil
    var descriptionReader: (() -> TVDescriptionView)? = nil
    var isRatingEditing = false
    /// Inline facts row shown above the action buttons. Mixes plain text
    /// (year / runtime / maturity) and outlined quality chips
    /// (4K / HDR / ATMOS / CC).
    let factsLine: [String]
    /// External ratings in server order, shown inline after the facts and
    /// before the genre labels. The row stays on one line: entries that
    /// don't fit drop from the end.
    var ratings: [DisplayRating] = []
    /// The viewer's own rating, shown after the external ratings and before
    /// the genres. It is in every candidate row, so the genres and then the
    /// external ratings give way before it does. On a series page it is the
    /// series' rating even while the line shows an episode's facts.
    var personalRating: TVHeroPersonalRating? = nil
    /// Optional credit line ("Starring …" / "Directed by …") under the synopsis.
    let starringText: String?
    /// Non-interactive playback readout shown directly below the credits. It
    /// reserves a stable slot while an episode's playback detail is loading,
    /// so changing carousel focus never moves the persistent action row.
    let playbackSummary: TVPlaybackSelectionSummary
    var showsPlaybackSummary = true
    /// Off on a page that never has a playback readout, so the hero keeps no
    /// slot free for one.
    var reservesPlaybackSummary = true
    /// A compact editorial header can retain the standard Movie backdrop
    /// geometry independently of its own layout height. Nil keeps both heights
    /// coupled, which is the default behavior for every other detail page.
    var backdropHeight: CGFloat? = nil
    var heroHeight: CGFloat = TVDetailLayout.heroHeight
    /// Makes `heroHeight` a minimum that tall text can lengthen, so the
    /// actions are never clipped. Needs actions one button tall.
    var growsToFitText = false
    /// Space above the title block. Series trims it at the Large card size so
    /// its taller episode rail stays on the first screen.
    var topInset: CGFloat = TVDetailLayout.heroTopInset
    /// Episode mode narrows only the editorial column. The logo keeps the
    /// same leading/top anchor while long episode copy wraps before it reaches
    /// the backdrop subject.
    var editorialContentWidth: CGFloat = TVDetailLayout.heroContentWidth
    /// Optional fixed footprint for the complete editorial stack. Series uses
    /// this to keep the action row on one baseline in Show and Season modes;
    /// changing episode text may never reflow the controls below it.
    var editorialReservedHeight: CGFloat? = nil
    /// Fixed metadata slot used by Series because Show facts and episode facts
    /// have different intrinsic widths and availability.
    var metadataReservedHeight: CGFloat = 0
    /// Reserves a stable synopsis footprint while adjacent episodes swap in.
    /// This keeps the selector and season tabs from moving when summaries have
    /// different lengths.
    var synopsisReservedHeight: CGFloat = 0
    /// The episode tabs take one line above the overview. This keeps the
    /// description directly above the actions, including for a shared file.
    var synopsisAccessory: AnyView? = nil
    /// Keeps the playback summary on one baseline whether the Show credit is
    /// present or the focused episode has no credit of its own.
    var creditReservedHeight: CGFloat = 0
    /// Vertical distance between editorial metadata and the hero controls.
    /// Series tightens this inside its fixed hero so Seasons gains clearance
    /// without moving the episode carousel down.
    var actionSpacing: CGFloat = 18
    /// Series keeps its compact layout but lets the standard Movie
    /// backdrop fade finish behind the season row. Movies retain the existing
    /// clipped hero through the default.
    var extendsBackdropFadeBelowHero = false
    @ViewBuilder let actions: () -> Actions
    /// Affordance rendered directly under the synopsis (e.g. the on-view
    /// description-translation control). Pass `{ EmptyView() }` when there's
    /// nothing to show.
    @ViewBuilder let belowSynopsis: () -> BelowSynopsis
    @ObservedObject private var advisoryAgePreference = AdvisoryAgePreferenceStore.shared
    /// Set only when `growsToFitText`.
    @State private var textHeight: CGFloat = 0

    /// The text's height follows its content and fixed width, never this
    /// value, so growing cannot feed back into the measurement. The action
    /// row is left out: it animates on every focus move.
    private var fittedHeight: CGFloat {
        guard growsToFitText else { return heroHeight }
        return max(heroHeight, topInset + textHeight + actionSpacing + TVDetailLayout.heroActionFootprint)
    }

    @ViewBuilder
    var body: some View {
        Group {
            if extendsBackdropFadeBelowHero {
                heroComposition
            } else {
                heroComposition.clipped()
            }
        }
        .task(id: overlayData?.advisoryAge) {
            guard (overlayData?.advisoryAge ?? 0) > 0 else { return }
            await advisoryAgePreference.hydrateIfNeeded()
        }
    }

    /// The hero lays out in an overlay on a slot of its fixed size, so the
    /// page never measures it. Laid out in the page's stack, every focus move
    /// in a rail below measured the facts row and synopsis again, which
    /// stalled older Apple TVs on each Up and Down.
    private var heroComposition: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: fittedHeight)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    backdrop
                    content
                }
            }
    }

    // MARK: - Backdrop

    private var backdrop: some View {
        // tvOS uses the same logical canvas on the HD and 4K. Measuring
        // the hero to size this overlay also lays out its text and actions.
        Color.clear.overlay(alignment: .topTrailing) {
            if let url = backdropUrl, !url.isEmpty {
                let artworkSize = TVBackdropArtworkLayout.artworkSize(
                    forViewportWidth: TVBackdropArtworkLayout.viewportWidth
                )
                AsyncImageView(
                    url: url,
                    thumbhash: backdropThumbhash,
                    targetSize: artworkSize,
                    contentMode: .fill,
                    maxDecodeScale: TVBackdropArtworkLayout.maxDecodeScale
                )
                .frame(width: artworkSize.width, height: artworkSize.height)
                .clipped()
                .mask { TVBackdropArtworkFadeMask() }
                .frame(height: backdropHeight ?? heroHeight, alignment: .top)
            }
        }
    }

    // MARK: - Content column

    private var content: some View {
        VStack(alignment: .leading, spacing: actionSpacing) {
            measuredEditorialColumn

            // Give the action cluster the full hero width with leading
            // content (instead of `HStack { actions(); Spacer() }`) so the
            // selector row inside can stretch its own focus section full-width
            // for Down navigation — a trailing Spacer would split the width
            // with that greedy child and leave the section too narrow.
            // Still a full-width focus destination so lower rails can move
            // "up" into this cluster even from a far-right card.
            //
            // The cluster hangs from an empty slot as an overlay, so its
            // layout never feeds back into the hero's. A focused action
            // widens with an animation on every Left and Right; laid out in
            // the stack, each frame of it measured the title, facts row and
            // synopsis again, which stalled older Apple TVs for about a
            // quarter of a second per press. Nothing sits below the cluster,
            // so the slot needs no height.
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: 0)
                .overlay(alignment: .topLeading) {
                    actions()
                        .padding(.top, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .focusSection()
                }
        }
        .padding(.top, topInset)
        .padding(.horizontal, TVDetailLayout.horizontalInset)
        .frame(
            maxWidth: .infinity,
            maxHeight: fittedHeight,
            alignment: .topLeading
        )
    }

    @ViewBuilder
    private var measuredEditorialColumn: some View {
        if growsToFitText {
            reservedEditorialColumn
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { textHeight = $0 }
        } else {
            reservedEditorialColumn
        }
    }

    @ViewBuilder
    private var reservedEditorialColumn: some View {
        if let editorialReservedHeight {
            ZStack(alignment: .topLeading) {
                editorialPrimaryInformationColumn
                    .frame(
                        height: max(
                            0,
                            editorialReservedHeight
                                - fixedDisclosureReservedHeight
                                - fixedDisclosureSpacing
                        ),
                        alignment: .topLeading
                    )
                    .clipped()

                // The episode credit and playback readout are one bottom-locked
                // disclosure block. Different synopsis lengths can no longer
                // move Starring, Version, Audio, Subtitles, or the action row.
                fixedDisclosureColumn
                    .frame(
                        width: editorialContentWidth,
                        height: editorialReservedHeight,
                        alignment: .bottomLeading
                    )
            }
            .frame(
                width: editorialContentWidth,
                height: editorialReservedHeight,
                alignment: .topLeading
            )
            .clipped()
        } else {
            editorialColumn
        }
    }

    private var editorialColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            editorialPrimaryInformationColumn
            creditBlock
            if reservesPlaybackSummary {
                TVPlaybackSelectionSummaryView(summary: playbackSummary)
                    .opacity(showsPlaybackSummary ? 1 : 0)
                    .accessibilityHidden(!showsPlaybackSummary)
            }
        }
        .frame(maxWidth: editorialContentWidth, alignment: .leading)
    }

    private var editorialPrimaryInformationColumn: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let eyebrow, !eyebrow.isEmpty {
                TVHeroEyebrow(text: eyebrow)
            }
            titleBlock
                .padding(.top, eyebrow == nil ? 0 : 2)
            reservedMetadataBlock
            synopsisBlock
            belowSynopsis()
        }
        .frame(maxWidth: editorialContentWidth, alignment: .leading)
    }

    private var fixedDisclosureColumn: some View {
        VStack(alignment: .leading, spacing: creditSummarySpacing) {
            creditBlock
            TVPlaybackSelectionSummaryView(summary: playbackSummary)
                .opacity(showsPlaybackSummary ? 1 : 0)
                .accessibilityHidden(!showsPlaybackSummary)
                .frame(
                    height: playbackSummaryReservedHeight,
                    alignment: .topLeading
                )
        }
        // Episode focus can replace all four strings in one model update. This
        // block is intentionally static: values change in place without an
        // inherited layout animation that makes the rows appear to bounce.
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var playbackSummaryReservedHeight: CGFloat { 44 }
    private var creditSummarySpacing: CGFloat { creditReservedHeight > 0 ? 8 : 0 }
    private var fixedDisclosureReservedHeight: CGFloat {
        creditReservedHeight + creditSummarySpacing + playbackSummaryReservedHeight
    }
    private var fixedDisclosureSpacing: CGFloat { 4 }

    @ViewBuilder
    private var reservedMetadataBlock: some View {
        if metadataReservedHeight > 0 {
            factsRow
                .frame(height: metadataReservedHeight, alignment: .leading)
                .clipped()
        } else {
            factsRow
        }
    }

    @ViewBuilder
    private var synopsisBlock: some View {
        if synopsisReservedHeight > 0 {
            synopsisContent
                .frame(height: synopsisReservedHeight, alignment: .topLeading)
        } else {
            synopsisContent
        }
    }

    @ViewBuilder
    private var synopsisContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            synopsisAccessory
            if let overview, !overview.isEmpty {
                TVHeroSynopsis(
                    overview: overview,
                    status: synopsisStatus,
                    maxLines: synopsisAccessory == nil ? 3 : 2,
                    reader: descriptionReader
                )
            }
        }
        .disabled(isRatingEditing)
    }

    @ViewBuilder
    private var creditBlock: some View {
        if creditReservedHeight > 0 {
            Group {
                if let starringText, !starringText.isEmpty {
                    heroCredit(starringText)
                }
            }
            .frame(height: creditReservedHeight, alignment: .leading)
            .clipped()
        } else if let starringText, !starringText.isEmpty {
            heroCredit(starringText)
        }
    }

    private var titleBlock: some View {
        TVDecodedLogoTitle(
            logoUrl: logoUrl,
            accessibilityLabel: title,
            maxWidth: 650,
            maxHeight: 160
        ) {
            TVHeroTitle(title: title)
        }
    }

    // MARK: - Facts + quality row

    @ViewBuilder
    private var factsRow: some View {
        if !factsLine.isEmpty || !ratings.isEmpty || personalRating != nil
            || !sourceTokens.isEmpty || !ratingChips.isEmpty {
            TVHeroFacts(
                ratingChips: ratingChips, factsLine: factsLine, ratings: ratings,
                personalRating: personalRating, sourceTokens: sourceTokens
            )
            .equatable()
        }
    }

    private var ratingChips: [String] {
        var chips = [ratingChip].compactMap { value in
            value.flatMap { $0.isEmpty ? nil : $0 }
        }
        if advisoryAgePreference.showsAdvisoryAge,
           let advisory = overlayData?.advisoryAgeBadgeLabel {
            chips.append(advisory)
        }
        return chips
    }

    private func heroCredit(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 23, weight: .regular))
            .foregroundColor(Color.white.opacity(0.70))
            .lineLimit(1)
    }
}

/// Measure the fixed chips and runtime once. Only the ratings compete for
/// the remaining width. Changes to Play, audio and subtitles leave this
/// line alone unless one of the displayed facts changes.
private struct TVHeroFacts: View, Equatable {
    let ratingChips: [String]
    let factsLine: [String]
    let ratings: [DisplayRating]
    let personalRating: TVHeroPersonalRating?
    let sourceTokens: [String]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(Array(ratingChips.enumerated()), id: \.offset) { _, chip in
                ratingBadge(chip).fixedSize()
            }
            ForEach(Array(factsLine.enumerated()), id: \.offset) { index, token in
                if index > 0 { metadataDivider }
                factsItem(token).fixedSize()
            }
            if !ratings.isEmpty {
                TVHeroRatingsLayout(spacing: 14) {
                    ForEach(Array(ratings.enumerated()), id: \.offset) { index, rating in
                        HStack(spacing: 14) {
                            if !factsLine.isEmpty || index > 0 { metadataDivider }
                            RatingEntryView(rating: rating, size: 24)
                                .foregroundColor(.white)
                        }
                        .fixedSize()
                    }
                }
                .clipped()
                .accessibilityElement(children: .combine)
            }
            if let personalRating {
                if !factsLine.isEmpty || !ratings.isEmpty { metadataDivider }
                TVHeroPersonalRatingEntry(rating: personalRating, size: 24)
            }
            ForEach(Array(sourceTokens.enumerated()), id: \.offset) { index, token in
                if !factsLine.isEmpty || !ratings.isEmpty || personalRating != nil || index > 0 {
                    metadataDivider
                }
                Text(token)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.90))
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
        }
    }

    private var metadataDivider: some View {
        Text("·")
            .font(.system(size: 22, weight: .semibold))
            .foregroundColor(Color.white.opacity(0.45))
    }

    private func ratingBadge(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 18, weight: .bold))
            .foregroundColor(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.white.opacity(0.78), lineWidth: 1.5)
            )
    }

    private func factsItem(_ value: String) -> some View {
        Text(value)
            .font(.system(size: 24, weight: .medium))
            .foregroundColor(Color.white.opacity(0.88))
    }
}

/// Keep as many complete scores as fit in server order. A ViewThatFits
/// candidate for every prefix used to build and measure the same scores
/// repeatedly as the hero, scroll view and focus engine proposed sizes.
struct TVHeroRatingsLayout: Layout {
    let spacing: CGFloat

    func makeCache(subviews: Subviews) -> [CGSize] {
        subviews.map { $0.sizeThatFits(.unspecified) }
    }

    func fittingSize(_ sizes: [CGSize], width: CGFloat) -> CGSize {
        guard var result = sizes.first else { return .zero }
        for size in sizes.dropFirst() {
            let next = result.width + spacing + size.width
            guard next <= width else { break }
            result.width = next
            result.height = max(result.height, size.height)
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) -> CGSize {
        fittingSize(cache, width: proposal.width ?? .infinity)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout [CGSize]) {
        // The width returned above ends exactly at the last complete score.
        // Lay the remaining entries beyond the clip, retaining all scores
        // in the combined VoiceOver label.
        var x = bounds.minX
        for (view, size) in zip(subviews, cache) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
        }
    }
}

// MARK: - Personal rating entry

/// The viewer's rating on the hero's metadata line.
struct TVHeroPersonalRating: Equatable {
    /// 1 to 10.
    let score: Int
    let isSeries: Bool

    /// Nil when unrated, so the line has no entry.
    init?(score: Int?, isSeries: Bool) {
        guard let score, score > 0 else { return nil }
        self.score = score
        self.isSeries = isSeries
    }
}

/// "You ★ 4.5", or "Your series rating ★ 4.5", styled like an external
/// score: the label dimmed, the value bold, the star in the rating accent.
private struct TVHeroPersonalRatingEntry: View {
    let rating: TVHeroPersonalRating
    let size: CGFloat

    @Environment(\.locale) private var locale

    var body: some View {
        let score = RatingScore(rating.score)
        let value = score.display(locale: locale)
        HStack(alignment: .firstTextBaseline, spacing: (size * 0.35).rounded()) {
            Text(rating.isSeries ? .detailRatingYourSeriesRating : .detailRatingYou)
                .font(.system(size: (size * 0.87).rounded(), weight: .semibold))
                .opacity(0.72)
            HStack(alignment: .firstTextBaseline, spacing: (size * 0.25).rounded()) {
                RatingStarView(fill: .full, size: (size * 0.8).rounded(), outline: .siloRatingStar)
                    // Sit the star on the baseline, as tall as the digits.
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - size * 0.06 }
                Text(value)
                    .font(.system(size: size, weight: .bold).monospacedDigit())
            }
        }
        .foregroundColor(.white)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(
            rating.isSeries ? .detailRatingA11YYoursSeries(value) : .detailRatingA11YYours(value)
        ))
    }
}

// MARK: - Title treatment

/// Heavy condensed display title. Splits on ": " into title + subtitle
/// when the source title contains a colon — e.g. "Monarch: Legacy of
/// Monsters" becomes a two-line composition with a larger lead and a
/// smaller, still-heavy underline, matching the Apple TV wordmark
/// treatment.
private struct TVHeroTitle: View {
    let title: String

    var body: some View {
        let parts = DetailHeroMetadata.splitTitle(title)
        VStack(alignment: .leading, spacing: 4) {
            Text(parts.primary.uppercased())
                .font(primaryFont)
                .foregroundColor(.white)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle = parts.subtitle {
                Text(subtitle.uppercased())
                    .font(subtitleFont)
                    .foregroundColor(Color.white.opacity(0.95))
                    .tracking(1.5)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private let primaryFont = Font.system(size: 92, weight: .black).width(.compressed)
    private let subtitleFont = Font.system(size: 40, weight: .heavy).width(.compressed)
}

/// Keeps the text identity on screen until server logo artwork has actually
/// decoded. A prefetched logo is seeded synchronously so warm detail entry does
/// not paint one intermediate frame of text before showing the finished art.
/// With title art off (`ui.title_art`) it never shows the logo.
struct TVDecodedLogoTitle<Fallback: View>: View {
    let logoUrl: String?
    let accessibilityLabel: String
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    @ViewBuilder let fallback: () -> Fallback

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    var body: some View {
        Group {
            if let normalizedLogoURL {
                let request = PosterImageCache.titleLogoRequest(for: normalizedLogoURL)
                let cachedImage = ImagePipeline.shared.cache[request]?.image
                LazyImage(
                    request: request,
                    transaction: Transaction(
                        animation: reduceMotion || cachedImage != nil
                            ? nil
                            : .easeInOut(duration: 0.2)
                    )
                ) { state in
                    if let image = state.image {
                        renderedLogo(image)
                            .transition(reduceMotion ? .identity : .opacity)
                    } else if let cachedImage {
                        renderedLogo(Image(platformImage: cachedImage))
                    } else {
                        fallback()
                    }
                }
                // LazyImage compares requests by cache identity, which a
                // re-signed URL keeps; reload on the URL itself.
                .id(normalizedLogoURL)
            } else {
                fallback()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    /// Nil while the profile has title art off on this device, which keeps
    /// the text title up for good.
    private var normalizedLogoURL: URL? {
        guard TitleArtPreferences.shared.showsTitleArt,
              let normalized = logoUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !normalized.isEmpty else {
            return nil
        }
        return URL(string: normalized)
    }

    private func renderedLogo(_ image: Image) -> some View {
        image
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                alignment: .bottomLeading
            )
            .accessibilityHidden(true)
    }
}

// MARK: - Eyebrow pill

private struct TVHeroEyebrow: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 18, weight: .semibold))
            .tracking(1.2)
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.55))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
            )
    }
}

// MARK: - Tokens

/// Fixed-width readout matching the Android TV detail branch. Labels stay in
/// place and unresolved values render quiet skeletons while the newly focused
/// episode's playback detail arrives.
private struct TVPlaybackSelectionSummaryView: View {
    let summary: TVPlaybackSelectionSummary

    @Environment(\.locale) private var locale

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            summaryItem(
                label: .detailReadoutVersion,
                spoken: { .detailVersionSpoken($0) },
                value: summary.version,
                slotWidth: 313,
                placeholderWidth: 128
            )
            summaryItem(
                label: .detailReadoutAudio,
                spoken: { .detailAudioSpoken($0) },
                value: summary.audio,
                slotWidth: 364,
                placeholderWidth: 166
            )
            summaryItem(
                label: .detailReadoutSubtitles,
                spoken: { .detailSubtitlesSpoken($0) },
                value: summary.subtitles,
                slotWidth: 338,
                placeholderWidth: 77
            )
        }
        // This matches the compact no-Restart action-row footprint. Starts stay
        // fixed between episodes, while unusually long values scale down inside
        // their own slot instead of wrapping or extending into the artwork.
        .frame(width: 1_031, height: 44, alignment: .topLeading)
    }

    private func summaryItem(
        label: LocalizedStringResource,
        spoken: (String) -> LocalizedStringResource,
        value: String?,
        slotWidth: CGFloat,
        placeholderWidth: CGFloat
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 23, weight: .bold))
                .tracking(0.9)
                .foregroundColor(Color.white.opacity(0.48))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Group {
                if let value {
                    Text(value)
                        .font(.system(size: 23, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.82))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .allowsTightening(true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.14))
                        .frame(width: placeholderWidth, height: 18)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(width: slotWidth, height: 44, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(spoken(value ?? AppLanguage.string(.detailReadoutLoading, locale: locale))))
    }
}
#endif
