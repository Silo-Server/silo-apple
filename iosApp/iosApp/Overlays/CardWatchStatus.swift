import SwiftUI

/// Sizes follow the final artwork frame, including the viewer's poster size
/// and any grid fitting. Apply Larger Text after limiting the base sizes.
struct WatchStatusMetrics {
    let checkDiameter: CGFloat
    let countHeight: CGFloat
    let fontSize: CGFloat
    let inset: CGFloat

    init(artwork: CGSize, variant: CardOverlays.Variant, dynamicTypeSize: DynamicTypeSize) {
        let textFactor = OverlayScale.textFactor(dynamicTypeSize)
        func points(_ value: CGFloat, within limits: ClosedRange<CGFloat>) -> CGFloat {
            min(max(value.rounded(), limits.lowerBound), limits.upperBound) * textFactor
        }

        // A wide still has room for a check in proportion to its height.
        // The count needs more space than the check, especially in dense TV rows.
        #if os(tvOS)
        checkDiameter = variant == .wide
            ? points(artwork.height * 0.125, within: 24...30)
            : points(artwork.width * 0.10, within: 24...30)
        countHeight = points(artwork.width * 0.14, within: 34...40)
        fontSize = points(artwork.width * 0.09, within: 23...26)
        inset = points(min(artwork.width, artwork.height) * 0.045, within: 8...12)
        #else
        checkDiameter = variant == .wide
            ? points(artwork.height * 0.125, within: 18...24)
            : points(artwork.width * 0.11, within: 16...20)
        countHeight = points(artwork.width * 0.14, within: 20...24)
        fontSize = points(artwork.width * 0.085, within: 11...13)
        inset = points(min(artwork.width, artwork.height) * 0.045, within: 5...9)
        #endif
    }

    /// At least the width `CardWatchStatus` takes, its inset included.
    func maxWidth(played: Bool, episodesLeft: Int?) -> CGFloat {
        if played { return checkDiameter + inset }
        guard let episodesLeft else { return 0 }
        // One more character than the digits, for a grouping separator.
        let count = CGFloat(String(episodesLeft).count + 1) * fontSize * 0.75
        return max(countHeight, count + fontSize * 0.8) + inset
    }
}

/// The top right corner belongs to the watched check or the number of
/// episodes left. The parent lays out other badges around its actual width.
struct CardWatchStatus: View {
    let played: Bool
    let episodesLeft: Int?
    let metrics: WatchStatusMetrics

    @Environment(\.locale) private var locale

    var body: some View {
        Group {
            if played {
                let diameter = metrics.checkDiameter
                let markSize = diameter * 0.70
                WatchedCheckMark()
                    .stroke(
                        .black,
                        style: StrokeStyle(lineWidth: markSize * 3.25 / 24, lineCap: .round, lineJoin: .round)
                    )
                    .frame(width: markSize, height: markSize)
                    .frame(width: diameter, height: diameter)
                    .background(Circle().fill(Color.siloWatchedBadge))
                    .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1))
            } else if let episodesLeft {
                Text(verbatim: LocaleFormat.integer(episodesLeft, locale: locale))
                    .font(.system(size: metrics.fontSize, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, metrics.fontSize * 0.4)
                    .frame(minWidth: metrics.countHeight)
                    .frame(height: metrics.countHeight)
                    .background(Capsule().fill(.black.opacity(0.65)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
            }
        }
        .shadow(color: .black.opacity(0.15), radius: 1.5, y: 1)
        .padding([.top, .trailing], metrics.inset)
        .accessibilityHidden(true)
    }
}

/// The web's check (Lucide's, in a 24-unit box), so the mark is the same
/// shape on every client.
private struct WatchedCheckMark: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = min(rect.width, rect.height) / 24
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit)
        }
        var path = Path()
        path.move(to: point(20, 6))
        path.addLine(to: point(9, 17))
        path.addLine(to: point(4, 12))
        return path
    }
}
