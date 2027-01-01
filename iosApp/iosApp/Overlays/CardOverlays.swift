import NukeUI
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Renders the enabled overlay badges for an item where the profile's prefs
/// place them: the top-left corner, the two bottom corners, and a rail
/// centred on each side edge. Designed to layer over a card's artwork, under
/// any focus chrome. Watch status also appears when profile badges are off.
///
/// The layout rules are the web's (`web/src/components/overlays/CardOverlays.tsx`
/// and `docs/architecture/card-overlays.md` in silo-server), so a card looks
/// the same on every client:
///
/// - A corner draws at most three badges and a rail four; the rest are
///   dropped rather than overlapping.
/// - The top-right corner belongs to `CardWatchStatus`. No badge is drawn
///   there, and the top row leaves room for it.
/// - A filled badge on a rail is a tab, flush against the card edge.
/// - The bottom corners share the bottom edge row by row.
/// - The `band` preset draws each edge's badges as one strip over a scrim.
struct CardOverlays: View {
    /// The measured poster overlay layer on the web Home carousel. The badges'
    /// lengths are in points at this card width and scale with the card.
    static let posterReferenceWidth: CGFloat = 185

    private static let maxBadgesPerCorner = 3
    private static let maxBadgesPerRail = 4

    /// Nil when the card has no metadata or the viewer turned badges off.
    let data: OverlayData?
    let played: Bool
    var episodesLeft: Int?
    let prefs: CardOverlayPrefs
    var variant: Variant = .poster
    /// The server's uploaded badge images by ref (`OverlayPrefsStore.images`).
    var images: [String: OverlayImageAsset] = [:]
    /// Set by hosts that draw a watch-progress bar along the bottom of the
    /// artwork. The bar occupies the same strip as the bottom badge row, so
    /// the row rises clear of it.
    var hasProgressBar = false

    enum Variant {
        case poster      // standard 2:3 poster card
        case wide        // backdrop card (continue watching, hero) — leaves
                         // headroom for the title block / progress bar.
    }

    var body: some View {
        let contents = contents
        if !contents.isEmpty {
            #if os(tvOS)
            if prefs.drawsUploadedImages(from: images) {
                // These load after the card appears.
                CardBadgeLayers(contents: contents).drawingGroup()
            } else {
                GeometryReader { proxy in
                    TVCardBadgeLayer(contents: contents, size: proxy.size)
                }
            }
            #else
            CardBadgeLayers(contents: contents)
            #endif
        }
    }

    /// The badges this card shows. Cards whose badges look the same have equal
    /// contents, whatever else is known about their titles.
    var contents: CardBadgeLayers.Contents {
        let preset = OverlayPresets.preset(prefs.preset).applying(prefs.style)
        return CardBadgeLayers.Contents(
            preset: prefs.preset,
            style: prefs.style,
            topLeft: resolve(.topLeft, preset: preset, limit: Self.maxBadgesPerCorner),
            bottomLeft: resolve(.bottomLeft, preset: preset, limit: Self.maxBadgesPerCorner),
            bottomRight: resolve(.bottomRight, preset: preset, limit: Self.maxBadgesPerCorner),
            leftRail: resolve(.leftEdge, preset: preset, limit: Self.maxBadgesPerRail),
            rightRail: resolve(.rightEdge, preset: preset, limit: Self.maxBadgesPerRail),
            played: played,
            episodesLeft: episodesLeft,
            variant: variant,
            hasProgressBar: hasProgressBar
        )
    }

    private func resolve(_ position: OverlayPosition, preset: OverlayPreset, limit: Int) -> [ResolvedBadge] {
        guard let data else { return [] }
        let badges = OverlayRegistry.enabled(at: position, in: prefs).compactMap {
            ResolvedBadge(def: $0, data: data, config: prefs.items[$0.id], preset: preset, images: images)
        }
        return Array(badges.prefix(limit))
    }
}

/// Lays out a card's badges and watch status over its artwork. On tvOS a card
/// shows an image of them instead, once `TVCardBadges` has drawn it.
struct CardBadgeLayers: View {
    /// Everything the layer draws.
    struct Contents: Hashable {
        let preset: PresetId
        let style: OverlayStyle?
        fileprivate let topLeft: [ResolvedBadge]
        fileprivate let bottomLeft: [ResolvedBadge]
        fileprivate let bottomRight: [ResolvedBadge]
        fileprivate let leftRail: [ResolvedBadge]
        fileprivate let rightRail: [ResolvedBadge]
        let played: Bool
        let episodesLeft: Int?
        let variant: CardOverlays.Variant
        let hasProgressBar: Bool

        var isEmpty: Bool {
            !played && episodesLeft == nil && topLeft.isEmpty && bottomLeft.isEmpty && bottomRight.isEmpty
                && leftRail.isEmpty && rightRail.isEmpty
        }
    }

    private static let edgeInset: CGFloat = 8
    private static let edgeGap: CGFloat = 8
    /// The share of the card's width a rail's badges may take.
    private static let railMaxWidth: CGFloat = 0.6

    let contents: Contents

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let preset = OverlayPresets.preset(contents.preset).applying(contents.style)
        GeometryReader { proxy in
            let scale = OverlayScale.value(
                cardWidth: proxy.size.width,
                variant: contents.variant,
                posterSize: UICustomizationPreferences.shared.cardPresentation.posterSize,
                dynamicTypeSize: dynamicTypeSize
            )
            let context = BadgeContext(preset: preset, scale: scale)
            let inset = Self.edgeInset * scale
            let bottomPadding = bottomInset(inset: inset)
            let band = preset.layout == .band
            // A filled badge on a rail sits flush against the edge as a tab;
            // a transparent one (minimal, band) keeps the corner inset.
            let flushRails = !band && preset.id != .minimal
            let railInset = flushRails ? 0 : inset
            let railWidth = proxy.size.width * Self.railMaxWidth

            ZStack {
                topRow(contents.topLeft, context: context, artwork: proxy.size)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                if !contents.leftRail.isEmpty {
                    BadgeStack(badges: contents.leftRail, alignment: .leading, context: context, rail: flushRails ? .left : nil)
                        .frame(maxWidth: railWidth, alignment: .leading)
                        .padding(.leading, railInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                if !contents.rightRail.isEmpty {
                    BadgeStack(badges: contents.rightRail, alignment: .trailing, context: context, rail: flushRails ? .right : nil)
                        .frame(maxWidth: railWidth, alignment: .trailing)
                        .padding(.trailing, railInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                }
                if !contents.bottomLeft.isEmpty || !contents.bottomRight.isEmpty {
                    if band {
                        // One centred strip for the whole bottom edge, left corner first.
                        BandMarks(badges: contents.bottomLeft + contents.bottomRight, context: context)
                            .padding(EdgeInsets(top: inset * 3, leading: inset, bottom: bottomPadding, trailing: inset))
                            .frame(maxWidth: .infinity)
                            .background(Self.bandScrim(from: .bottom))
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    } else {
                        BottomRows(left: contents.bottomLeft, right: contents.bottomRight, context: context, gap: Self.edgeGap * scale)
                            .padding(EdgeInsets(top: 0, leading: inset, bottom: bottomPadding, trailing: inset))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        // Positions are on the artwork, which doesn't mirror: the layer lays
        // out left to right in every language, as on web.
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func topRow(_ badges: [ResolvedBadge], context: BadgeContext, artwork: CGSize) -> some View {
        let inset = context.length(Self.edgeInset)
        let gap = context.length(Self.edgeGap)
        let hasStatus = contents.played || contents.episodesLeft != nil
        let metrics = WatchStatusMetrics(artwork: artwork, variant: contents.variant, dynamicTypeSize: dynamicTypeSize)
        let status = CardWatchStatus(played: contents.played, episodesLeft: contents.episodesLeft, metrics: metrics)

        if badges.isEmpty {
            if hasStatus { status }
        } else if context.preset.layout == .band {
            // Let the band drop trailing marks to fit the remaining width.
            HStack(alignment: .top, spacing: gap) {
                BandMarks(badges: badges, context: context)
                    .padding(.top, inset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if hasStatus { status }
            }
            .padding(.leading, inset)
            .padding(.trailing, hasStatus ? 0 : inset)
            .padding(.bottom, inset * 3)
            .background(Self.bandScrim(from: .top))
        } else {
            // Reserve the actual localized count first. Each badge can use
            // the remaining width without moving either corner down.
            HStack(alignment: .top, spacing: 3) {
                BadgeStack(
                    badges: badges, alignment: .leading, context: context,
                    statusRoom: hasStatus
                        ? artwork.width - inset - 3 - metrics.maxWidth(played: contents.played, episodesLeft: contents.episodesLeft)
                        : nil
                )
                    .padding([.top, .leading], inset)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                if hasStatus { status.layoutPriority(1) }
            }
            .padding(.trailing, hasStatus ? 0 : inset)
        }
    }

    private func bottomInset(inset: CGFloat) -> CGFloat {
        switch contents.variant {
        // Wide cards leave more bottom room because a title block or
        // progress bar typically sits under the image.
        case .wide: return 24
        // The bar keeps its size on small posters, so the badges clear it by
        // a fixed distance rather than one (scaled) inset step.
        case .poster: return contents.hasProgressBar ? max(inset * 2, ProgressBar.badgeClearance) : inset
        }
    }

    /// The band layout's scrim, darkest at the card edge it starts from.
    private static func bandScrim(from edge: VerticalEdge) -> LinearGradient {
        LinearGradient(
            stops: [
                .init(color: .black.opacity(0.85), location: 0),
                .init(color: .black.opacity(0.6), location: 0.55),
                .init(color: .black.opacity(0), location: 1),
            ],
            startPoint: edge == .top ? .top : .bottom,
            endPoint: edge == .top ? .bottom : .top
        )
    }
}

// MARK: - Scale

/// Metadata badges follow the card and the viewer's text size.
/// Watch status shares the text factor and has its own size limits.
enum OverlayScale {
    /// Badges grow with text size up to this much; past it they would cover
    /// a small poster. Smaller-than-default text never shrinks them.
    static let maxTextFactor: CGFloat = 1.35

    static func value(
        cardWidth: CGFloat,
        variant: CardOverlays.Variant,
        posterSize: CardPosterSize,
        dynamicTypeSize: DynamicTypeSize
    ) -> CGFloat {
        cardScale(cardWidth: cardWidth, variant: variant, posterSize: posterSize)
            * textFactor(dynamicTypeSize)
    }

    /// A poster's lengths are measured on the web's 185-point card and scale
    /// with its width. A wide card's are drawn at their reference size on a
    /// standard-size card and follow the card-size setting from there.
    static func cardScale(cardWidth: CGFloat, variant: CardOverlays.Variant, posterSize: CardPosterSize) -> CGFloat {
        switch variant {
        case .poster: cardWidth / CardOverlays.posterReferenceWidth
        case .wide: posterSize.scale
        }
    }

    /// How much body text has grown from the default text size, held to
    /// `1...maxTextFactor`. Only iPhone and iPad have a text-size setting.
    static func textFactor(_ size: DynamicTypeSize) -> CGFloat {
        #if os(iOS)
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
        let grown = UIFontMetrics(forTextStyle: .body).scaledValue(for: 100, compatibleWith: traits) / 100
        return min(max(grown, 1), maxTextFactor)
        #else
        return 1
        #endif
    }
}

// MARK: - Badge resolution

/// What one badge draws for an item. A missing label suppresses the badge.
private struct ResolvedBadge: Identifiable, Hashable {
    let id: OverlayId
    let label: String
    let formatLines: [String]
    let iconId: OverlayIconId?
    let accent: OverlayColor?
    /// Uploaded images: one in the icon's place, or one for the whole badge.
    let image: OverlayImageAsset?
    let valueImage: OverlayImageAsset?
    /// The rating's source mark and bare score, when the badge has both.
    let sourceMark: String?
    let score: String?

    init?(
        def: OverlayDef,
        data: OverlayData,
        config: OverlayItemConfig?,
        preset: OverlayPreset,
        images: [String: OverlayImageAsset]
    ) {
        guard let label = def.getValue(data), !label.isEmpty else { return nil }
        let candidateIcon = def.getIcon?(data) ?? def.iconId
        let showIcon = def.iconCapable && candidateIcon != nil && (config?.showIcon ?? preset.preferIcon)
        let score = def.getScore?(data)
        id = def.id
        self.label = label
        formatLines = OverlayRegistry.formatLines(for: def.id, data: data)
        iconId = showIcon ? candidateIcon : nil
        accent = (config?.accentColor ?? def.defaultAccent).flatMap(OverlayColor.init(hex:))
        image = config?.image.flatMap { images[$0] }
        valueImage = def.getValueKey?(data).flatMap { config?.valueImages[$0] }.flatMap { images[$0] }
        sourceMark = score == nil ? nil : def.sourceMark
        self.score = score
    }

    /// A wordmark icon (HDR10, ATMOS, ...) spells its text as the mark
    /// itself; when the label says the same thing, showing both reads
    /// "HDR10 HDR10".
    var labelRepeatsIcon: Bool {
        guard let mark = iconId?.wordmark else { return false }
        return mark.caseInsensitiveCompare(label.trimmingCharacters(in: .whitespaces)) == .orderedSame
    }
}

/// The preset and card scale every badge on one card shares.
private struct BadgeContext {
    let preset: OverlayPreset
    let scale: CGFloat

    func length(_ points: CGFloat) -> CGFloat { points * scale }
    var fontSize: CGFloat { preset.fontSize * scale }
    var stackGap: CGFloat { preset.stackGap * scale }
}

private enum Rail {
    case left
    case right
}

// MARK: - Layouts

/// One position's badges, stacked.
private struct BadgeStack: View {
    let badges: [ResolvedBadge]
    let alignment: HorizontalAlignment
    let context: BadgeContext
    var rail: Rail? = nil
    /// The width beside the watch status, for badges that share its row.
    var statusRoom: CGFloat? = nil

    var body: some View {
        VStack(alignment: alignment, spacing: context.stackGap) {
            ForEach(badges) { badge in
                OverlayBadgeView(badge: badge, context: context, rail: rail, statusRoom: statusRoom)
            }
        }
    }
}

/// The two bottom corners, drawn one row per level from the bottom up, so
/// each badge shares its width only with the badge beside it. Side-by-side
/// columns would each be as wide as their widest badge, and a long badge in
/// one corner would cut the other corner's badges short even where the pair
/// at each height fits. A pair too wide for the card wraps, the right badge
/// onto a line of its own, so only a badge wider than the card on its own is
/// cut short.
private struct BottomRows: View {
    let left: [ResolvedBadge]
    let right: [ResolvedBadge]
    let context: BadgeContext
    let gap: CGFloat

    var body: some View {
        let levels = max(left.count, right.count)
        VStack(spacing: context.stackGap) {
            ForEach(0..<levels, id: \.self) { level in
                row(left: badge(left, at: level, of: levels), right: badge(right, at: level, of: levels))
            }
        }
    }

    /// Level 0 is the top row, so the shorter corner lines up with the bottom.
    private func badge(_ badges: [ResolvedBadge], at level: Int, of levels: Int) -> ResolvedBadge? {
        let index = badges.count - levels + level
        return index >= 0 ? badges[index] : nil
    }

    @ViewBuilder
    private func row(left: ResolvedBadge?, right: ResolvedBadge?) -> some View {
        switch (left, right) {
        case let (left?, right?):
            BadgePairLayout(gap: gap, wrappedGap: context.stackGap) {
                OverlayBadgeView(badge: left, context: context)
                OverlayBadgeView(badge: right, context: context)
            }
        case let (left?, nil):
            OverlayBadgeView(badge: left, context: context)
                .frame(maxWidth: .infinity, alignment: .leading)
        case let (nil, right?):
            OverlayBadgeView(badge: right, context: context)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case (nil, nil):
            EmptyView()
        }
    }
}

/// Two badges at opposite ends of a line, or the second on a line of its own
/// when they don't fit side by side. `ViewThatFits` would build both
/// arrangements, and so every badge twice, for each card a row brings in.
private struct BadgePairLayout: Layout {
    let gap: CGFloat
    let wrappedGap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let line = ideal[0].width + gap + ideal[1].width
        let width = proposal.width ?? line
        if line <= width {
            return CGSize(width: width, height: max(ideal[0].height, ideal[1].height))
        }
        let wrapped = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
        return CGSize(width: width, height: wrapped[0].height + wrappedGap + wrapped[1].height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified) }
        let fits = ideal[0].width + gap + ideal[1].width <= bounds.width
        let size = fits ? ProposedViewSize.unspecified : ProposedViewSize(width: bounds.width, height: nil)
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: fits ? bounds.maxY : bounds.minY),
            anchor: fits ? .bottomLeading : .topLeading,
            proposal: size
        )
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: size)
    }
}

/// The band layout draws an edge's badges as one row of marks with thin
/// dividers between them. The row shows the marks that fit whole, in the
/// viewer's order, and drops the rest, as a corner drops badges past its
/// cap: a cut mark ("AT…") says nothing. Only a first mark too wide on its
/// own truncates.
private struct BandMarks: View {
    let badges: [ResolvedBadge]
    let context: BadgeContext

    var body: some View {
        if badges.count < 2 {
            row(badges)
        } else {
            // The longest row that fits; the single-mark row is the fallback
            // and the only one that may truncate.
            ViewThatFits(in: .horizontal) {
                ForEach((1...badges.count).reversed(), id: \.self) { count in
                    row(Array(badges.prefix(count)))
                }
            }
        }
    }

    private func row(_ marks: [ResolvedBadge]) -> some View {
        HStack(spacing: context.stackGap) {
            ForEach(Array(marks.enumerated()), id: \.element.id) { index, badge in
                if index > 0 {
                    Rectangle()
                        .fill(.white.opacity(0.4))
                        .frame(width: 1, height: context.fontSize * 0.9)
                }
                OverlayBadgeView(badge: badge, context: context)
            }
        }
    }
}

// MARK: - Badge

/// Renders one resolved badge on a media card.
private struct OverlayBadgeView: View {
    /// An uploaded image that replaces a whole badge is this many times the
    /// height of the text badge it stands in for, so a logo reads as a logo.
    private static let valueImageScale: CGFloat = 1.6

    let badge: ResolvedBadge
    let context: BadgeContext
    var rail: Rail? = nil
    /// The width beside the watch status, for a badge that shares its row.
    var statusRoom: CGFloat? = nil

    /// Uploaded images that did not load (an administrator deleted one); the
    /// badge falls back to what it draws without them.
    @State private var failedImages: Set<URL> = []

    private var preset: OverlayPreset { context.preset }

    var body: some View {
        if let valueImage = usable(badge.valueImage) {
            let height = context.length((preset.fontSize + preset.paddingBlock * 2) * Self.valueImageScale)
            uploadedImage(valueImage, height: height)
        } else if let statusRoom, !clearlyFits(in: statusRoom) {
            ViewThatFits(in: .horizontal) {
                widths(for: badge.label)
                if badge.formatLines.count > 1 {
                    VStack(alignment: .leading, spacing: context.stackGap) {
                        ForEach(badge.formatLines.indices, id: \.self) { index in
                            ViewThatFits(in: .horizontal) {
                                widths(for: badge.formatLines[index], showIcon: index == 0)
                            }
                        }
                    }
                } else if badge.score != nil {
                    // A source and its score can both be fixed width. Keep
                    // them together and readable even on the narrowest cards.
                    textBadge(badge.label, compact: true, stackRating: true).fontWidth(.condensed)
                }
            }
        } else {
            textBadge(badge.label)
        }
    }

    /// True when the badge fits in `room` even if every character is as wide
    /// as it is tall, so there's no need to build the narrower versions too.
    private func clearlyFits(in room: CGFloat) -> Bool {
        guard badge.image == nil, badge.sourceMark == nil else { return false }
        // The widest icon is a six-letter wordmark.
        let icon = badge.iconId == nil ? 0 : preset.iconSize * 5 + preset.iconGap
        let text = CGFloat(badge.label.count) * preset.fontSize * (1 + preset.trackingEm)
        let edges = max(preset.borderWidth ?? 0, preset.accentBarWidth ?? 0) * 2
        return context.length(preset.paddingInline * 2 + edges + icon + text) < room
    }

    /// Try the preset at its normal width before tightening the spacing,
    /// then the glyphs. The point size follows the viewer's text setting.
    @ViewBuilder
    private func widths(for title: String, showIcon: Bool = true) -> some View {
        textBadge(title, showIcon: showIcon)
        textBadge(title, compact: true, showIcon: showIcon)
        textBadge(title, compact: true, showIcon: showIcon).fontWidth(.condensed)
    }

    private func usable(_ asset: OverlayImageAsset?) -> OverlayImageAsset? {
        guard let asset else { return nil }
        if let url = asset.url, failedImages.contains(url) { return nil }
        return asset
    }

    private func textBadge(
        _ title: String, compact: Bool = false, showIcon: Bool = true, stackRating: Bool = false
    ) -> some View {
        let paint = preset.paint(badge.accent)
        let foreground = paint.foreground.color
        let iconImage = showIcon ? usable(badge.image) : nil
        // An uploaded image beside a rating stands for its source, so the
        // label drops the mark; the plate preset draws the mark as a chip.
        let sourceChip = iconImage == nil && (preset.sourceChips || stackRating) ? badge.sourceMark : nil
        let scoreOnly = (iconImage != nil || sourceChip != nil) && badge.score != nil
        let text = scoreOnly ? badge.score : (badge.labelRepeatsIcon ? nil : title)
        let borderWidth = context.length(max(preset.borderWidth ?? 0, 0))
        let barWidth = rail == .left ? nil : accentBarWidth(paint)
        let shape = OverlayBadgeShape(cornerStyle: preset.cornerStyle, scale: context.scale, flushEdge: rail)

        let inline = context.length(compact ? min(3, preset.paddingInline) : preset.paddingInline)
        let block = context.length(preset.paddingBlock) + borderWidth
        let gap = context.length(compact ? min(2, preset.iconGap) : preset.iconGap)
        let layout = stackRating ? AnyLayout(VStackLayout(spacing: gap)) : AnyLayout(HStackLayout(spacing: gap))
        // On everything drawn in the text colour: a wordmark icon can be the
        // badge's only text. A source chip is its own solid fill.
        let textShadow = BadgeShadow(shadow: preset.textShadow, scale: context.scale)
        return layout {
            if let iconImage {
                uploadedImage(iconImage, height: context.length(preset.iconSize))
            } else if let sourceChip {
                if preset.sourceChips {
                    sourceChipView(sourceChip, color: badge.accent ?? .white, fit: stackRating)
                } else {
                    label(sourceChip, color: foreground).minimumScaleFactor(0.5).modifier(textShadow)
                }
            } else if showIcon, let iconId = badge.iconId {
                OverlayIcon(
                    iconId: iconId, size: context.length(preset.iconSize), tint: foreground,
                    fitWordmark: statusRoom != nil && compact
                )
                .modifier(textShadow)
            }
            if let text {
                // A cut score ("6.") misleads, so a bare score never truncates.
                label(text, color: foreground)
                    .fixedSize(horizontal: scoreOnly && !stackRating, vertical: false)
                    .minimumScaleFactor(stackRating ? 0.5 : 1)
                    .modifier(textShadow)
            }
        }
        // A border sits outside the padding, as CSS draws it. A rail tab has
        // none on the side against the card edge.
        .padding(EdgeInsets(
            top: block, leading: inline + (rail == .left ? 0 : max(borderWidth, barWidth ?? 0)),
            bottom: block, trailing: inline + (rail == .right ? 0 : borderWidth)
        ))
        .background {
            if let barWidth, let bar = paint.accentBar {
                ZStack(alignment: .leading) {
                    shape.fill(paint.background.color)
                    Rectangle().fill(bar.color).frame(width: barWidth)
                }
                .clipShape(shape)
                .modifier(BadgeShadow(shadow: preset.boxShadow, scale: context.scale))
            } else {
                shape.fill(paint.background.color)
                    .modifier(BadgeShadow(shadow: preset.boxShadow, scale: context.scale))
            }
        }
        .overlay {
            if borderWidth > 0 {
                // The stroke runs past the flush edge and is clipped there,
                // so a rail tab is open on that side.
                shape.strokeBorder((paint.border ?? paint.foreground).color, lineWidth: borderWidth)
                    .padding(.leading, rail == .left ? -borderWidth : 0)
                    .padding(.trailing, rail == .right ? -borderWidth : 0)
                    .clipped()
            }
        }
    }

    /// The accent bar `.square` draws on a badge's left side.
    private func accentBarWidth(_ paint: OverlayBadgePaint) -> CGFloat? {
        guard let width = preset.accentBarWidth, paint.accentBar != nil else { return nil }
        return context.length(width)
    }

    /// One line of badge text. The frame is the web's `leading-none`: the
    /// line is as tall as the font size, so padding alone sets the badge's
    /// height.
    private func label(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: context.fontSize, weight: preset.fontWeight))
            .tracking(preset.trackingEm * context.fontSize)
            .textCase(preset.uppercase ? .uppercase : nil)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(height: context.fontSize)
    }

    /// A rating's source mark as an accent-coloured chip ahead of the score.
    private func sourceChipView(_ mark: String, color: OverlayColor, fit: Bool) -> some View {
        let fontSize = context.fontSize
        return label(mark, color: color.readableText.color)
            .fixedSize(horizontal: !fit, vertical: true)
            .minimumScaleFactor(fit ? 0.5 : 1)
            .padding(.horizontal, fontSize * 0.35)
            .padding(.vertical, fontSize * 0.15)
            .background(RoundedRectangle(cornerRadius: fontSize * 0.2).fill(color.color))
    }

    private func uploadedImage(_ asset: OverlayImageAsset, height: CGFloat) -> some View {
        Group {
            if let url = asset.url {
                LazyImage(url: url) { state in
                    if let image = state.image {
                        image.resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Color.clear
                    }
                }
                .onCompletion { result in
                    if case .failure = result { failedImages.insert(url) }
                }
            } else {
                Color.clear
            }
        }
        .aspectRatio(asset.aspectRatio, contentMode: .fit)
        .frame(height: height)
    }
}

/// A badge's outline: a pill or a rounded rectangle, with the corners on a
/// rail tab's flush edge left square.
private struct OverlayBadgeShape: InsettableShape {
    let cornerStyle: OverlayPreset.CornerStyle
    let scale: CGFloat
    let flushEdge: Rail?
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let limit = min(rect.width, rect.height) / 2
        let radius: CGFloat
        switch cornerStyle {
        case .capsule: radius = limit
        case .rounded(let points): radius = max(0, min(points * scale - insetAmount, limit))
        }
        let left = flushEdge == .left ? 0 : radius
        let right = flushEdge == .right ? 0 : radius
        return Path(
            roundedRect: rect,
            cornerRadii: RectangleCornerRadii(
                topLeading: left, bottomLeading: left, bottomTrailing: right, topTrailing: right
            ),
            style: .circular
        )
    }

    func inset(by amount: CGFloat) -> OverlayBadgeShape {
        var shape = self
        shape.insetAmount += amount
        return shape
    }
}

/// A CSS `text-shadow` or `box-shadow`, whose blur radius is about twice
/// SwiftUI's.
private struct BadgeShadow: ViewModifier {
    let shadow: OverlayShadow?
    let scale: CGFloat

    func body(content: Content) -> some View {
        if let shadow {
            content.shadow(
                color: shadow.color.color,
                radius: shadow.blur * scale / 2,
                x: shadow.x * scale,
                y: shadow.y * scale
            )
        } else {
            content
        }
    }
}
