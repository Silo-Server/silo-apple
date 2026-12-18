import SwiftUI

/// Keep the Settings background consistent when the active profile changes.
struct SettingsBackdrop: View {
    var body: some View {
        ZStack {
            Color.siloSettingsCanvas

            GeometryReader { proxy in
                let width = max(proxy.size.width, 320)
                let height = max(proxy.size.height, 480)
                ZStack {
                    RadialGradient(
                        stops: [
                            .init(color: Color.siloBrandBlue.opacity(0.18), location: 0.0),
                            .init(color: Color.siloBrandBlue.opacity(0.063), location: 0.45),
                            .init(color: .clear, location: 0.82),
                        ],
                        center: UnitPoint(x: 0.5, y: -0.04),
                        startRadius: 0,
                        endRadius: max(width * 0.72, height * 0.44)
                    )

                    RadialGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.03), location: 0.0),
                            .init(color: .clear, location: 0.52),
                        ],
                        center: UnitPoint(x: 0.18, y: 0.0),
                        startRadius: 0,
                        endRadius: max(width * 0.5, height * 0.35)
                    )
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
