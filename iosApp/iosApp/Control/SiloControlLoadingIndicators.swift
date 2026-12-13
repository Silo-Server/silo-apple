import SwiftUI

/// Shared motion primitives for Silo Remote's loading and switching feedback
/// across iPhone, iPad, and Apple TV. Every animation honors
/// `accessibilityReduceMotion` by falling back to a calm static treatment.

/// Sleek indeterminate sweeping progress bar used in place of an empty
/// scrubber on iOS and below the title card on Apple TV while playback
/// prepares or switches.
struct SiloControlShimmerProgressBar: View {
    var height: CGFloat = 4
    var tint: Color = .siloPrimary
    var trackColor: Color = Color.white.opacity(0.16)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)

                if reduceMotion {
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.45), tint.opacity(0.85), tint.opacity(0.45)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: width * 0.45)
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    TimelineView(.animation) { context in
                        let period = 1.45
                        let raw = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: period)
                        let normalized = (raw < 0 ? raw + period : raw) / period
                        // Ease-in-out sweep across the full width with smooth entry and exit.
                        let eased = normalized < 0.5
                            ? 2 * normalized * normalized
                            : 1 - pow(-2 * normalized + 2, 2) / 2
                        let barWidth = width * 0.42
                        let travel = width + barWidth
                        let offset = -barWidth + travel * eased

                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        tint.opacity(0.0),
                                        tint.opacity(0.85),
                                        Color.siloOnSurface.opacity(0.95),
                                        tint.opacity(0.85),
                                        tint.opacity(0.0),
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: barWidth)
                            .offset(x: offset)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Smooth luminous rotating arc ring sized for both the iOS remote's circular
/// transport button and the Apple TV's standby / switching emblem.
struct SiloControlLoadingRing: View {
    var diameter: CGFloat
    var lineWidth: CGFloat
    var color: Color = .siloOnSurface
    var trackColor: Color = Color.white.opacity(0.18)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(trackColor, lineWidth: lineWidth)

            if reduceMotion {
                Circle()
                    .trim(from: 0.08, to: 0.42)
                    .stroke(
                        color,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            } else {
                TimelineView(.animation) { context in
                    let period = 1.05
                    let t = context.date.timeIntervalSinceReferenceDate
                    let angle = (t.truncatingRemainder(dividingBy: period) / period) * 360
                    let breathe = 0.5 + 0.5 * sin(t * 2.6)
                    let arcEnd = 0.24 + 0.14 * breathe

                    Circle()
                        .trim(from: 0.0, to: arcEnd)
                        .stroke(
                            AngularGradient(
                                gradient: Gradient(stops: [
                                    .init(color: color.opacity(0.08), location: 0.0),
                                    .init(color: color.opacity(0.75), location: 0.18),
                                    .init(color: color, location: arcEnd),
                                ]),
                                center: .center
                            ),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                        )
                        .rotationEffect(.degrees(angle - 90))
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

/// Subtle expanding halo ring for the Apple TV remote transition emblem and
/// iOS remote loading button.
struct SiloControlPulseHalo: View {
    var diameter: CGFloat
    var color: Color = .siloPrimary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Circle()
                .stroke(color.opacity(0.28), lineWidth: 2)
                .frame(width: diameter * 1.16, height: diameter * 1.16)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            TimelineView(.animation) { context in
                let period = 1.9
                let t = context.date.timeIntervalSinceReferenceDate
                let p1 = (t.truncatingRemainder(dividingBy: period) / period)
                let n1 = p1 < 0 ? p1 + 1 : p1
                let n2 = (n1 + 0.5).truncatingRemainder(dividingBy: 1.0)

                ZStack {
                    haloRing(progress: n1)
                    haloRing(progress: n2)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func haloRing(progress: Double) -> some View {
        let scale = 1.0 + progress * 0.42
        let opacity = (1.0 - progress) * 0.36
        return Circle()
            .stroke(color.opacity(opacity), lineWidth: 2)
            .frame(width: diameter, height: diameter)
            .scaleEffect(scale)
    }
}
