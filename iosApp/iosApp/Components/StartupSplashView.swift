import SwiftUI

/// The Auger launch (the shaft extends, the ribbon winds on, the mark slides
/// aside, the wordmark arrives), played in full on every launch over the app
/// as it loads. Every layer is cut from the wordmark lockup and keeps its
/// canvas, so the last frame is the lockup itself.
struct StartupSplashView: View {
    private static let displayDuration: Duration = .seconds(3)

    let onFinished: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startDate: Date?

    var body: some View {
        ZStack {
            Color.siloBackground.ignoresSafeArea()

            GeometryReader { proxy in
                let width = lockupWidth(in: proxy.size)
                TimelineView(.animation(paused: reduceMotion)) { context in
                    StartupSplashCanvas(time: time(at: context.date))
                }
                .frame(width: width, height: width * StartupSplashCanvas.lockup.height / StartupSplashCanvas.lockup.width)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
            .ignoresSafeArea()
        }
        .accessibilityLabel(.shellSplashLoading)
        .task {
            startDate = Date()
            try? await Task.sleep(for: reduceMotion ? .seconds(1) : Self.displayDuration)
            guard !Task.isCancelled else { return }
            onFinished()
        }
    }

    private func lockupWidth(in container: CGSize) -> CGFloat {
        #if os(iOS)
        min(container.width * 0.6, 320)
        #else
        min(container.width * 0.25, 440)
        #endif
    }

    private func time(at date: Date) -> Double {
        if reduceMotion { return .infinity }
        return startDate.map { date.timeIntervalSince($0) } ?? 0
    }
}

/// Paints the launch at one moment, back to front.
private struct StartupSplashCanvas: View {
    static let lockup = CGSize(width: 1760.87, height: 720)
    private static let markWidth: CGFloat = 323.2
    private static let shaftWidth: CGFloat = 124.1

    /// Half turns of the ribbon in winding order. It crosses the front of the
    /// shaft right to left and returns behind it left to right.
    private static let halfTurns: [(image: String, isFront: Bool)] = [
        ("AugerLaunchFlight1", true), ("AugerLaunchReturn1", false),
        ("AugerLaunchFlight2", true), ("AugerLaunchReturn2", false),
        ("AugerLaunchFlight3", true),
    ]

    let time: Double

    var body: some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / Self.lockup.width, y: size.width / Self.lockup.width)

            var word = context
            let arrival = Self.eased(progress(from: 1.8, to: 2.25))
            word.opacity = arrival
            word.translateBy(x: (1 - arrival) * -40, y: 0)
            draw("AugerLaunchWord", in: word)

            // The mark starts in the middle of the screen.
            let slide = Self.eased(progress(from: 1.35, to: 1.9))
            context.translateBy(x: (1 - slide) * (Self.lockup.width - Self.markWidth) / 2, y: 0)

            drawHalfTurns(front: false, in: context)

            var shaft = context
            let shaftHeight = Self.lockup.height * Self.eased(progress(from: 0, to: 0.45))
            shaft.clip(to: Path(
                roundedRect: CGRect(
                    x: (Self.markWidth - Self.shaftWidth) / 2, y: (Self.lockup.height - shaftHeight) / 2,
                    width: Self.shaftWidth, height: shaftHeight
                ),
                cornerRadius: Self.shaftWidth / 2
            ))
            draw("AugerLaunchShaft", in: shaft)

            drawHalfTurns(front: true, in: context)
        }
    }

    private func drawHalfTurns(front: Bool, in context: GraphicsContext) {
        let length = (1.3 - 0.25) / Double(Self.halfTurns.count)
        for (index, turn) in Self.halfTurns.enumerated() where turn.isFront == front {
            let start = 0.25 + Double(index) * length
            // A point on a turning helix crosses the shaft on a cosine.
            let width = Self.markWidth * (1 - cos(.pi * progress(from: start, to: start + length))) / 2
            guard width > 0 else { continue }
            var clipped = context
            clipped.clip(to: Path(CGRect(
                x: turn.isFront ? Self.markWidth - width : 0, y: 0, width: width, height: Self.lockup.height
            )))
            draw(turn.image, in: clipped)
        }
    }

    private func draw(_ image: String, in context: GraphicsContext) {
        context.draw(Image(image), in: CGRect(origin: .zero, size: Self.lockup))
    }

    private func progress(from start: Double, to end: Double) -> Double {
        min(max((time - start) / (end - start), 0), 1)
    }

    private static func eased(_ progress: Double) -> Double {
        1 - pow(1 - progress, 3)
    }
}

extension EnvironmentValues {
    /// True while the startup splash covers the app being built underneath it.
    @Entry var isStartupSplashVisible = false
}
