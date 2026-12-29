import SwiftUI

/// How the player draws text subtitles over a picture that fills `videoRect`.
/// Settings measures a line drawn the same way.
extension AetherSubtitleRenderStyle {
    func plainText(_ value: String, videoRect: CGRect) -> Text {
        Text(value)
            .font(font(fontFamily, size: scaledFontSize(
                fontSizeAt1080Lines,
                videoRect: videoRect
            )))
            .foregroundColor(color(
                foreground,
                opacity: foregroundOpacity
            ))
    }

    func decorated(_ text: Text, videoRect: CGRect) -> some View {
        let scale = playfieldScale(for: videoRect)
        let edgeOffset = max(
            0.5,
            min(2, fontSizeAt1080Lines * 0.03) * scale
        )
        let outline = drawsOutline ? color(outlineColor) : .clear
        let raised = drawsRaisedEdge ? Color.white.opacity(0.8) : .clear
        let depressed = drawsDepressedEdge ? Color.black.opacity(0.9) : .clear
        let dropShadow = drawsDropShadow ? Color.black.opacity(0.85) : .clear
        let boxHorizontalPadding = drawsBox ? max(6, 10 * scale) : 0
        let boxVerticalPadding = drawsBox ? max(3, 5 * scale) : 0
        let windowHorizontalPadding = windowOpacity > 0 ? max(4, 6 * scale) : 0
        let windowVerticalPadding = windowOpacity > 0 ? max(3, 4 * scale) : 0

        return text
            .multilineTextAlignment(.center)
            .shadow(color: outline, radius: 0, x: edgeOffset, y: edgeOffset)
            .shadow(color: outline, radius: 0, x: -edgeOffset, y: edgeOffset)
            .shadow(color: outline, radius: 0, x: edgeOffset, y: -edgeOffset)
            .shadow(color: outline, radius: 0, x: -edgeOffset, y: -edgeOffset)
            .shadow(color: raised, radius: 0, x: -edgeOffset, y: -edgeOffset)
            .shadow(color: depressed, radius: 0, x: edgeOffset, y: edgeOffset)
            .shadow(
                color: dropShadow,
                radius: max(1, 3 * scale),
                x: max(0.5, 1.5 * scale),
                y: max(0.5, 2 * scale)
            )
            .padding(.horizontal, boxHorizontalPadding)
            .padding(.vertical, boxVerticalPadding)
            .background {
                if drawsBox {
                    RoundedRectangle(cornerRadius: max(2, 5 * scale), style: .continuous)
                        .fill(color(boxColor, opacity: boxOpacity))
                }
            }
            .padding(.horizontal, windowHorizontalPadding)
            .padding(.vertical, windowVerticalPadding)
            .background {
                if windowOpacity > 0 {
                    RoundedRectangle(
                        cornerRadius: windowCornerRadiusAt1080Lines * scale,
                        style: .continuous
                    )
                    .fill(color(windowColor, opacity: windowOpacity))
                }
            }
    }

    /// Every family draws at exactly `size`, which the caller has already
    /// scaled to the video. Dynamic Type must not scale a named family again.
    func font(_ family: FontFamily, size: CGFloat) -> Font {
        switch family {
        case .sansSerif:
            return .system(size: size, weight: .semibold)
        case .serif:
            return .system(size: size, weight: .semibold, design: .serif)
        case .monospace:
            return .system(size: size, weight: .semibold, design: .monospaced)
        case .custom(let name):
            return .custom(name, fixedSize: size)
        }
    }

    func scaledFontSize(_ points: Double, videoRect: CGRect) -> CGFloat {
        max(8, CGFloat(points) * playfieldScale(for: videoRect))
    }

    private func playfieldScale(for videoRect: CGRect) -> CGFloat {
        max(0.01, videoRect.height / 1_080)
    }

    func color(
        _ rgb: RGB,
        opacity: Double = 1
    ) -> Color {
        Color(
            .sRGB,
            red: rgb.red,
            green: rgb.green,
            blue: rgb.blue,
            opacity: max(0, min(1, opacity))
        )
    }
}
