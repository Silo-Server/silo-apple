import SwiftUI

// Drawing shared by the iPhone, iPad, Mac and Apple TV gap cards. Sizes
// scale with `scale`: 1 on iPhone, about 1.6 on Apple TV.

enum EpisodeGapStyle {
    /// Amber 500, the missing cards' accent.
    static let amber = Color(hex: "#F59E0B")

    /// Narrow cards leave out a folded run's aired range under the pill.
    static func isNarrow(width: CGFloat) -> Bool {
        width < 320
    }

    /// How far the centred pill moves up on a card of `size`: on a narrow
    /// card, where the bottom-trailing `chip` would reach under it, it sits
    /// midway in the space above the chip, at least `inset` from the top;
    /// otherwise it stays centred.
    static func pillLift(in size: CGSize, pill: CGSize, chip: CGSize, inset: CGFloat = 0) -> CGFloat {
        let centredTop = (size.height - pill.height) / 2
        let chipTop = size.height - chip.height
        let reachesUnderChip = chip.width > 0 && chip.height > 0
            && (size.width + pill.width) / 2 > size.width - chip.width
            && centredTop + pill.height > chipTop
        guard reachesUnderChip else { return 0 }
        return max(centredTop - max((chipTop - pill.height) / 2, inset), 0)
    }
}

/// What VoiceOver says a gap's settled request control does, on every
/// platform: a Notify me control reads as a toggle, on while it shows
/// Notifying. Callers choose how a control that is sending reads.
enum EpisodeGapAccessibility {
    static func hint(for state: EpisodeGapRequestState, season: Int, locale: Locale) -> String {
        switch state {
        case .requestable: AppLanguage.string(.detailMissingRequestHint(season), locale: locale)
        case .notifyMe: AppLanguage.string(.detailMissingNotifyHint(season), locale: locale)
        case .notifying: AppLanguage.string(.detailMissingStopNotifyHint(season), locale: locale)
        case .none, .pending, .requested, .notifyPending: ""
        }
    }

    static func traits(for state: EpisodeGapRequestState) -> AccessibilityTraits {
        switch state {
        case .notifyMe: .isToggle
        case .notifying: [.isToggle, .isSelected]
        case .none, .requestable, .pending, .requested, .notifyPending: []
        }
    }
}

/// The gap card's artwork: faded grayscale art (hatched for upcoming), the
/// air-date pill, and the kind's outline.
struct EpisodeGapStill<Accessory: View>: View {
    @Environment(\.locale) private var locale
    let gap: EpisodeGap
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    var scale: CGFloat = 1
    /// Replaces the air-date pill's text (a stack's "100 missing episodes").
    var pillText: String? = nil
    /// A smaller line under the pill (a stack's aired range).
    var pillDetail: String? = nil
    /// Off while a focus ring takes the outline's place.
    var showsOutline = true
    /// Off on a list row's small still, whose caption carries the pill's
    /// text instead.
    var showsPill = true
    /// When set, the art and pill read as one element with this label. The
    /// accessory (a Request chip) stays its own element, so its action can
    /// be reached.
    var accessibilityLabel: String? = nil
    /// Called when the art's image fails to load.
    var onArtLoadFailed: (() -> Void)? = nil
    @ViewBuilder var accessory: () -> Accessory
    @State private var pillSize: CGSize = .zero
    @State private var chipSize: CGSize = .zero

    private var pillLift: CGFloat {
        EpisodeGapStyle.pillLift(
            in: CGSize(width: width, height: height), pill: pillSize, chip: chipSize, inset: pillInset
        )
    }

    /// The least room the pill keeps from the card's edges.
    private var pillInset: CGFloat { 4 * scale }

    var body: some View {
        ZStack {
            labelled(artwork)
            accessory()
                .onGeometryChange(for: CGSize.self) { $0.size } action: { chipSize = $0 }
                .frame(width: width, height: height, alignment: .bottomTrailing)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay { if showsOutline { outline } }
    }

    @ViewBuilder
    private func labelled(_ content: some View) -> some View {
        if let accessibilityLabel {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
        } else {
            content
        }
    }

    private var artwork: some View {
        ZStack {
            Color.siloSurfaceElevated

            switch gap.art {
            case .image(let url, let thumbhash):
                AsyncImageView(
                    url: url,
                    thumbhash: thumbhash,
                    targetSize: CGSize(width: width, height: height),
                    contentMode: .fill,
                    placeholderStyle: .artwork,
                    placeholderSymbol: nil,
                    onLoadFailed: onArtLoadFailed.map { failed in { (_: Error) in failed() } }
                )
                .frame(width: width, height: height)
                .grayscale(1)
                .opacity(gap.kind == .upcoming ? 0.25 : 0.4)
            case .blank:
                Image(systemName: "calendar")
                    .font(.system(size: 30 * scale, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.18))
                    // Above the pill; with no pill (a list row's small
                    // still) it stays centred. A pill moved up above the
                    // chip leaves it no room.
                    .offset(y: showsPill ? -40 * scale : 0)
                    .opacity(showsPill && pillLift > 0 ? 0 : 1)
            }

            if gap.kind == .upcoming {
                EpisodeGapHatch(spacing: 9 * scale, lineWidth: 1 * scale)
            }

            if showsPill {
                VStack(spacing: 6 * scale) {
                    pill
                    if let pillDetail {
                        Text(pillDetail)
                            .font(.system(size: 11 * scale, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.8))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 8 * scale)
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { pillSize = $0 }
                .offset(y: -pillLift)
                .padding(pillInset)
                .frame(width: width, height: height)
            }
        }
        .frame(width: width, height: height)
    }

    /// The pill at full size where it fits the card; on a narrower card
    /// it drops its icon, then shrinks its text.
    private var pill: some View {
        ViewThatFits(in: .horizontal) {
            pill(showsIcon: true).fixedSize()
            pill(showsIcon: false).fixedSize()
            pill(showsIcon: false)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pill(showsIcon: Bool) -> some View {
        HStack(spacing: 5 * scale) {
            if showsIcon {
                Image(systemName: gap.kind == .upcoming ? "calendar" : "exclamationmark.circle")
            }
            Text(pillText ?? gap.pillText(locale: locale))
        }
        .font(.system(size: 12 * scale, weight: .semibold))
        .foregroundStyle(Color.black)
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 5 * scale)
        .background(Capsule().fill(gap.kind == .upcoming ? Color.siloPrimary : EpisodeGapStyle.amber))
        .lineLimit(1)
    }

    @ViewBuilder
    private var outline: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        switch gap.kind {
        case .upcoming:
            shape.strokeBorder(
                Color.siloOnSurface.opacity(0.3),
                style: StrokeStyle(lineWidth: 1.5 * scale, dash: [6 * scale, 4 * scale])
            )
        case .missing:
            shape.strokeBorder(EpisodeGapStyle.amber.opacity(0.6), lineWidth: 1.5 * scale)
        }
    }
}

/// Faint diagonal stripes over an upcoming card's art.
struct EpisodeGapHatch: View {
    var spacing: CGFloat = 9
    var lineWidth: CGFloat = 1

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += spacing
            }
            context.stroke(path, with: .color(.white.opacity(0.07)), lineWidth: lineWidth)
        }
        .allowsHitTesting(false)
    }
}

/// The outlined "UPCOMING" / "MISSING" tag.
struct EpisodeGapTag: View {
    let kind: EpisodeGapKind
    var scale: CGFloat = 1

    var body: some View {
        let color = kind == .upcoming ? Color.siloPrimary : EpisodeGapStyle.amber
        Text(kind.tag)
            .textCase(.uppercase)
            .font(.system(size: 9.5 * scale, weight: .heavy))
            .tracking(0.6 * scale)
            .foregroundStyle(color)
            .padding(.horizontal, 5 * scale)
            .padding(.vertical, 1.5 * scale)
            .overlay(RoundedRectangle(cornerRadius: 4 * scale).stroke(color, lineWidth: 1 * scale))
            .fixedSize()
    }
}

/// A folded run on a touch or pointer screen: the first missing episode's
/// card at full size, with two thin edges peeking out below it like stacked
/// notifications. The edges add `2 * edgeHeight` under the card; callers
/// take that out of the gap above the caption so the row keeps its height.
struct EpisodeGapStackStill<Accessory: View>: View {
    @Environment(\.locale) private var locale
    let stack: EpisodeGapStack
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    var scale: CGFloat = 1
    let edgeHeight: CGFloat
    var showsPill = true
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        let isNarrow = EpisodeGapStyle.isNarrow(width: width)
        VStack(spacing: 0) {
            EpisodeGapStill(
                gap: stack.first, width: width, height: height, cornerRadius: cornerRadius,
                scale: scale,
                pillText: stack.countText(locale: locale),
                pillDetail: isNarrow ? nil : stack.airedText(locale: locale),
                showsPill: showsPill,
                accessory: accessory
            )
            EpisodeGapStackEdges(width: width, edgeHeight: edgeHeight, lineWidth: 1 * scale, cornerRadius: cornerRadius)
        }
        .frame(width: width)
    }
}

/// The two edges under a folded run's front card: 92% then 84% of its
/// width, centred, each open at the top and rounded at the bottom.
struct EpisodeGapStackEdges: View {
    let width: CGFloat
    let edgeHeight: CGFloat
    let lineWidth: CGFloat
    /// The front card's corner radius, so the edges curve like the card.
    let cornerRadius: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            edge(fraction: 0.92, fillOpacity: 0.9, borderOpacity: 0.45)
            edge(fraction: 0.84, fillOpacity: 0.7, borderOpacity: 0.25)
        }
        .frame(width: width)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The bottom of a whole card tucked behind the one above: its top,
    /// and so its top line, sits above the strip and is clipped away.
    private func edge(fraction: CGFloat, fillOpacity: Double, borderOpacity: Double) -> some View {
        let card = RoundedRectangle(cornerRadius: cornerRadius)
        return card
            .fill(Color.siloSurfaceElevated.opacity(fillOpacity))
            .overlay(card.strokeBorder(EpisodeGapStyle.amber.opacity(borderOpacity), lineWidth: lineWidth))
            .frame(width: width * fraction, height: edgeHeight + 2 * cornerRadius)
            .frame(height: edgeHeight, alignment: .bottom)
            .clipped()
    }
}

/// The Fold card at either end of an unfolded run.
struct EpisodeGapFoldStill: View {
    @Environment(\.locale) private var locale
    let stack: EpisodeGapStack
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    var scale: CGFloat = 1
    var isFocused = false

    var body: some View {
        VStack(spacing: 6 * scale) {
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 18 * scale, weight: .semibold))
            Text(.detailMissingFold)
                .font(.system(size: 13 * scale, weight: .semibold))
            Text(stack.countText(locale: locale))
                .font(.system(size: 11 * scale, weight: .medium))
                .multilineTextAlignment(.center)
                .foregroundStyle(isFocused ? Color.black.opacity(0.75) : Color.siloSecondaryText)
        }
        .foregroundStyle(isFocused ? Color.black : EpisodeGapStyle.amber)
        .lineLimit(2)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 4 * scale)
        .frame(width: width, height: height)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(isFocused ? EpisodeGapStyle.amber : EpisodeGapStyle.amber.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(
                    EpisodeGapStyle.amber.opacity(0.7),
                    style: StrokeStyle(lineWidth: 1.5 * scale, dash: [5 * scale, 4 * scale])
                )
        )
    }
}

/// How a season picker entry for fileless seasons looks: a missing season
/// or a run of them in amber with the missing marker, an upcoming season
/// dashed with a calendar, a Fold entry dashed amber with the fold icon.
enum SeasonGapPillKind {
    case missing
    case upcoming
    case run
    case fold

    init?(_ entry: SeasonPickerEntry) {
        switch entry {
        case .season: return nil
        case .unavailable(let season): self = season.state == .upcoming ? .upcoming : .missing
        case .run: self = .run
        case .fold: self = .fold
        }
    }

    /// The icon a pill leads with; Fold draws its chevrons itself.
    var systemImage: String? {
        switch self {
        case .missing, .run: "exclamationmark.circle"
        case .upcoming: "calendar"
        case .fold: nil
        }
    }

    /// The accent: amber for missing seasons, the foreground for upcoming.
    var accent: Color {
        self == .upcoming ? Color.siloOnSurface : EpisodeGapStyle.amber
    }

    var isDashed: Bool { self == .upcoming || self == .fold }
}

/// A season picker pill's text with its kind's icon, and an upcoming
/// season's premiere date after its name.
struct SeasonGapPillLabel: View {
    let kind: SeasonGapPillKind
    let title: String
    var date: String? = nil
    /// Filled (selected or focused): the icon takes the text's colour.
    var isFilled = false
    var iconSize: CGFloat = 13

    var body: some View {
        HStack(spacing: 6) {
            icon
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(isFilled ? Color.black : kind.accent)
            Text(title)
            if let date {
                Text(date)
                    .opacity(0.65)
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var icon: some View {
        if let systemImage = kind.systemImage {
            Image(systemName: systemImage)
        } else {
            // Fold: two chevrons pointing at each other, as on the web.
            // Apart, so they never cross into a close "×".
            HStack(spacing: iconSize * 0.1) {
                Image(systemName: "chevron.right")
                Image(systemName: "chevron.left")
            }
            .imageScale(.small)
            .environment(\.layoutDirection, .leftToRight)
        }
    }
}

/// A season picker pill's capsule: filled while selected or focused,
/// otherwise outlined in its kind's accent (dashed for upcoming and Fold).
struct SeasonGapPillBackground: View {
    let kind: SeasonGapPillKind
    let isFilled: Bool
    var lineWidth: CGFloat = 1.5

    var body: some View {
        if isFilled {
            Capsule().fill(kind == .upcoming ? Color.white : EpisodeGapStyle.amber)
        } else {
            Capsule()
                .fill(kind.accent.opacity(0.08))
                .overlay(
                    Capsule().strokeBorder(
                        kind.accent.opacity(kind == .upcoming ? 0.45 : 0.6),
                        style: StrokeStyle(lineWidth: lineWidth, dash: kind.isDashed ? [5, 4] : [])
                    )
                )
        }
    }
}

extension View {
    /// Says why a missing card's season request failed, as the request page
    /// does. The card stays requestable, so the user can try again.
    func episodeGapRequestErrorAlert(_ store: EpisodeGapsStore) -> some View {
        alert(
            Text(.requestsDetailTitleFailed),
            isPresented: Binding(
                get: { store.requestError != nil },
                set: { if !$0 { store.clearRequestError() } }
            )
        ) {
            Button(.commonDone, role: .cancel) { store.clearRequestError() }
        } message: {
            Text(verbatim: store.requestError ?? "")
        }
    }

    /// Reads the season's request state again when the page reappears or
    /// the app becomes active, if its last read failed or a request
    /// outdated it.
    func retriesEpisodeGapRequestState(_ store: EpisodeGapsStore, seasonId: String?) -> some View {
        modifier(EpisodeGapRequestRetry(store: store, seasonId: seasonId))
    }

    /// Reads the season request states again when a request for the title
    /// is made, cancelled or removed elsewhere (My Requests, the request
    /// page), and shows a follow toggled there.
    func reloadsEpisodeGapRequests(_ store: EpisodeGapsStore) -> some View {
        let bus = RequestsEventBus.shared
        return onChange(of: bus.lastUpdate) { _, record in
            guard store.concerns(record) else { return }
            Task { await store.reloadRequestStates() }
        }
        .onChange(of: bus.lastRemoval) { _, record in
            guard store.concernsRemoval(record) else { return }
            Task { await store.reloadRequestStates() }
        }
        .onChange(of: bus.lastTitleState) { _, update in
            guard let update else { return }
            Task { await store.applyTitleState(update) }
        }
    }
}

private struct EpisodeGapRequestRetry: ViewModifier {
    let store: EpisodeGapsStore
    let seasonId: String?
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear(perform: retry)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { retry() }
            }
    }

    private func retry() {
        guard let seasonId else { return }
        Task { await store.retryRequestState(for: seasonId) }
    }
}
