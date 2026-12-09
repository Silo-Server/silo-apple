import SwiftUI

// Drawing shared by the iPhone, iPad, Mac and Apple TV gap cards. Sizes
// scale with `scale`: 1 on iPhone, about 1.6 on Apple TV.

enum EpisodeGapStyle {
    /// Amber 500, the missing cards' accent.
    static let amber = Color(hex: "#F59E0B")

    /// Narrow cards put the pill near the top, so the Request chip at the
    /// bottom never covers it.
    static func isNarrow(width: CGFloat) -> Bool {
        width < 320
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
    /// Puts the pill near the top, clear of a bottom chip on a narrow card.
    var pillAtTop = false
    /// Off while a focus ring takes the outline's place.
    var showsOutline = true
    /// When set, the art and pill read as one element with this label. The
    /// accessory (a Request chip) stays its own element, so its action can
    /// be reached.
    var accessibilityLabel: String? = nil
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        ZStack {
            labelled(artwork)
            accessory()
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
                    placeholderSymbol: nil
                )
                .frame(width: width, height: height)
                .grayscale(1)
                .opacity(gap.kind == .upcoming ? 0.25 : 0.4)
            case .blank:
                Image(systemName: "calendar")
                    .font(.system(size: 30 * scale, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.18))
                    .offset(y: pillAtTop ? 12 * scale : -40 * scale)
            }

            if gap.kind == .upcoming {
                EpisodeGapHatch(spacing: 9 * scale, lineWidth: 1 * scale)
            }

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
            .padding(.top, pillAtTop ? 12 * scale : 0)
            .frame(width: width, height: height, alignment: pillAtTop ? .top : .center)
        }
        .frame(width: width, height: height)
    }

    private var pill: some View {
        HStack(spacing: 5 * scale) {
            Image(systemName: gap.kind == .upcoming ? "calendar" : "exclamationmark.circle")
            Text(pillText ?? gap.pillText(locale: locale))
        }
        .font(.system(size: 12 * scale, weight: .semibold))
        .foregroundStyle(Color.black)
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 5 * scale)
        .background(Capsule().fill(gap.kind == .upcoming ? Color.siloPrimary : EpisodeGapStyle.amber))
        .lineLimit(1)
        .fixedSize()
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
    @Environment(\.locale) private var locale
    let kind: EpisodeGapKind
    var scale: CGFloat = 1

    var body: some View {
        let color = kind == .upcoming ? Color.siloPrimary : EpisodeGapStyle.amber
        Text(kind.tagText(locale: locale))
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
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        let isNarrow = EpisodeGapStyle.isNarrow(width: width)
        VStack(spacing: 0) {
            EpisodeGapStill(
                gap: stack.first, width: width, height: height, cornerRadius: cornerRadius,
                scale: scale,
                pillText: stack.countText(locale: locale),
                pillDetail: isNarrow ? nil : stack.airedText(locale: locale),
                pillAtTop: isNarrow,
                accessory: accessory
            )
            EpisodeGapStackEdges(width: width, edgeHeight: edgeHeight, lineWidth: 1 * scale)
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

    var body: some View {
        VStack(spacing: 0) {
            edge(fraction: 0.92, fillOpacity: 0.9, borderOpacity: 0.45)
            edge(fraction: 0.84, fillOpacity: 0.7, borderOpacity: 0.25)
        }
        .frame(width: width)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func edge(fraction: CGFloat, fillOpacity: Double, borderOpacity: Double) -> some View {
        UnevenRoundedRectangle(bottomLeadingRadius: edgeHeight, bottomTrailingRadius: edgeHeight)
            .fill(Color.siloSurfaceElevated.opacity(fillOpacity))
            .overlay(
                OpenTopBorder(radius: edgeHeight)
                    .stroke(EpisodeGapStyle.amber.opacity(borderOpacity), lineWidth: lineWidth)
            )
            .frame(width: width * fraction, height: edgeHeight)
    }

    /// The sides and bottom, without the top line.
    private struct OpenTopBorder: Shape {
        let radius: CGFloat

        func path(in rect: CGRect) -> Path {
            let r = min(radius, rect.height, rect.width / 2)
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
            path.addArc(
                center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r,
                startAngle: .degrees(180), endAngle: .degrees(90), clockwise: true
            )
            path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
            path.addArc(
                center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r,
                startAngle: .degrees(90), endAngle: .degrees(0), clockwise: true
            )
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            return path
        }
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
    /// page).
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
