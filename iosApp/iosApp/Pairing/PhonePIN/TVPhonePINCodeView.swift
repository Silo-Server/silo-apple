#if os(tvOS)
import SwiftUI

/// The QR code beside the TV's PIN keypad. Nothing in it takes focus.
struct TVPhonePINCodeView: View {
    /// Nil while the server replaces a request: the card keeps its place.
    let link: String?

    private static let codeSize: CGFloat = 368
    /// Four modules of the smallest code a link needs, the quiet zone
    /// scanners expect.
    private static let quietZone: CGFloat = 38

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.white
                if let link {
                    QRCodeView(content: link, size: Self.codeSize)
                } else {
                    ProgressView().tint(.black.opacity(0.5))
                }
            }
            .frame(width: Self.codeSize, height: Self.codeSize)
            .padding(Self.quietZone)
            .background {
                // The shadow is the card's alone: the quiet zone stays white.
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.45), radius: 24, y: 14)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(.phonePinTvCodeLabel)
            .accessibilityHidden(link == nil)

            Text(.phonePinTvTitle)
                .font(.system(size: 36, weight: .bold))
                .foregroundStyle(Color.siloOnSurface)
                .padding(.top, 34)
            Text(.phonePinTvBody)
                .font(.system(size: 26))
                .foregroundStyle(Color.siloOnSurface.opacity(0.62))
                .padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .frame(width: 560)
    }
}
#endif
