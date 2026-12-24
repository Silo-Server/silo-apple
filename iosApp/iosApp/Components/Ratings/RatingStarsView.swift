import SwiftUI

/// The shared star for rating chips and controls.
struct RatingStarView: View {
    let fill: RatingStarFill
    let size: CGFloat
    var outline: Color = .siloRatingStarOutline
    var accent: Color = .siloRatingStar

    var body: some View {
        // The design's stroke is 1.6 of the star's 24-unit box.
        let style = StrokeStyle(lineWidth: size * 1.6 / 24, lineJoin: .round)
        ZStack(alignment: .leading) {
            RatingStarShape().stroke(outline, style: style)
            if fill != .empty {
                ZStack {
                    RatingStarShape().fill(accent)
                    RatingStarShape().stroke(accent, style: style)
                }
                .mask(alignment: .leading) {
                    Rectangle().frame(width: size * fill.fraction)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The design's ten-point star, in a square box (24 units, points at
/// 12,2.5 through 9.1,8.6). Stroke it with round joins at 1.6/24 of the
/// box for the outline.
struct RatingStarShape: Shape {
    private static let points: [CGPoint] = [
        CGPoint(x: 12, y: 2.5), CGPoint(x: 14.9, y: 8.6), CGPoint(x: 21.5, y: 9.5),
        CGPoint(x: 16.7, y: 14.1), CGPoint(x: 17.9, y: 20.7), CGPoint(x: 12, y: 17.5),
        CGPoint(x: 6.1, y: 20.7), CGPoint(x: 7.3, y: 14.1), CGPoint(x: 2.5, y: 9.5),
        CGPoint(x: 9.1, y: 8.6),
    ]

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let scale = side / 24
        let origin = CGPoint(x: rect.midX - side / 2, y: rect.midY - side / 2)
        var path = Path()
        path.addLines(Self.points.map { CGPoint(x: origin.x + $0.x * scale, y: origin.y + $0.y * scale) })
        path.closeSubpath()
        return path
    }
}
