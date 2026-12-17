import SwiftUI

/// Derives a calm, cinema-safe ambient accent tint from the active profile so
/// switching profiles shifts the subtle top radial wash on the Settings canvas.
enum ProfileAmbientAccent {
    private static let palette: [Color] = [
        Color(red: 214 / 255, green: 104 / 255, blue: 52 / 255),  // Warm copper
        Color(red: 74 / 255, green: 134 / 255, blue: 214 / 255),  // Cinema cobalt
        Color(red: 156 / 255, green: 94 / 255, blue: 210 / 255),  // Soft plum
        Color(red: 56 / 255, green: 168 / 255, blue: 132 / 255),  // Deep emerald
        Color(red: 198 / 255, green: 84 / 255, blue: 108 / 255),  // Velvet rose
        Color(red: 186 / 255, green: 142 / 255, blue: 68 / 255),  // Warm brass
    ]

    static var defaultAccent: Color { palette[0] }

    static func color(for profile: UserProfile?) -> Color {
        guard let profile else { return defaultAccent }
        let seed = "\(profile.id)|\(profile.name)|\(profile.avatarEmoji ?? "")"
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return palette[Int(hash % UInt64(palette.count))]
    }
}

/// Deep Theatre Glass canvas (`#060608`) with a subtle radial top ambient wash
/// tinted by the active profile accent color. Shared across iOS, iPadOS, macOS,
/// and tvOS Settings.
struct SettingsBackdrop: View {
    var accentColor: Color? = nil

    private var resolvedAccent: Color {
        accentColor ?? ProfileAmbientAccent.color(for: CurrentProfileStore.shared.profile)
    }

    var body: some View {
        ZStack {
            Color.siloSettingsCanvas

            GeometryReader { proxy in
                let width = max(proxy.size.width, 320)
                let height = max(proxy.size.height, 480)
                ZStack {
                    RadialGradient(
                        stops: [
                            .init(color: resolvedAccent.opacity(0.14), location: 0.0),
                            .init(color: resolvedAccent.opacity(0.045), location: 0.45),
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
