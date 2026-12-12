#if os(iOS)
import SwiftUI
import UIKit

struct AudioConcentricGlassSurface: ViewModifier {
    var tintOpacity: Double = 0.24
    var minimumCornerRadius: CGFloat = 28

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            let shape = ConcentricRectangle(
                corners: .concentric(minimum: .fixed(minimumCornerRadius)),
                isUniform: true
            )
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(tintOpacity))
        } else {
            let shape = RoundedRectangle(cornerRadius: minimumCornerRadius, style: .continuous)
            content
                .clipShape(shape)
                .siloGlass(in: shape, tint: .black.opacity(tintOpacity))
                .overlay(
                    shape
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        .allowsHitTesting(false)
                )
        }
    }
}

/// Compact AirPlay audio output picker (prioritizing speakers and headphones).
struct AudioAirPlayButton: View {
    let accent: Color
    var size: CGFloat = 38
    var showsBackground: Bool = true

    var body: some View {
        AirPlayRoutePicker(
            onPresentingRoutes: { _ in },
            prioritizesVideoDevices: false,
            tintColor: UIColor(Color.siloOnSurface),
            activeTintColor: UIColor(accent)
        )
        .frame(width: size, height: size)
        .background {
            if showsBackground {
                Circle()
                    .fill(.white.opacity(0.08))
                    .overlay(Circle().strokeBorder(Color.siloOutline, lineWidth: 1))
            }
        }
        .contentShape(Circle())
    }
}
#endif
