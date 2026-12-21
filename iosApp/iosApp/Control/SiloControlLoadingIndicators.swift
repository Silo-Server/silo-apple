import SwiftUI

/// Shared motion primitives for Silo Remote's loading and switching feedback
/// across iPhone, iPad, and Apple TV. Every animation honors
/// `accessibilityReduceMotion` by falling back to a calm static treatment.

private var remoteAnimationInterval: TimeInterval? {
    #if os(iOS)
    ProcessInfo.processInfo.isLowPowerModeEnabled ? 1.0 / 30 : nil
    #else
    1.0 / 30
    #endif
}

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
                    TimelineView(.animation(minimumInterval: remoteAnimationInterval)) { context in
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
                TimelineView(.animation(minimumInterval: remoteAnimationInterval)) { context in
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

/// The same mark bridges discovery, standby and the incoming player. Its
/// highlight follows wall time so changing views cannot restart the sweep.
struct SiloControlLoadingMark: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: remoteAnimationInterval, paused: reduceMotion)) { time in
            let phase = reduceMotion ? 0.5 :
                time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4
            let intensity = 0.5 - 0.5 * cos(phase * 2 * .pi)
            let mark = Image("SiloMark").resizable().scaledToFit().frame(height: size * 0.58)
            ZStack {
                Circle().fill(
                    RadialGradient(colors: [Color.siloPrimary.opacity(0.44 + 0.2 * intensity), .indigo.opacity(0.13), .clear],
                                   center: .center, startRadius: 0, endRadius: size * 0.92)
                )
                .frame(width: size * 2, height: size * 2)
                Circle().fill(Color.white.opacity(0.065))
                Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: max(1, size / 130))
                mark
                    .shadow(color: Color.siloPrimary.opacity(0.7), radius: size * 0.13)
                    .overlay {
                        if !reduceMotion {
                            LinearGradient(colors: [.clear, Color.white.opacity(0.75), .clear],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: size * 0.36)
                                .offset(y: size * (0.5 - phase))
                                .frame(height: size * 0.58)
                                .mask(mark)
                        }
                    }
            }
            .frame(width: size, height: size)
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
