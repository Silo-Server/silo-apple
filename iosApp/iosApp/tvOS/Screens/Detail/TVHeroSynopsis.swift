#if os(tvOS)
import SwiftUI

/// A description that fits is just text. A clipped one is a native focus
/// target above the actions, with the same footprint in either focus state.
struct TVHeroSynopsis: View {
    let overview: String
    var status: DescriptionTranslationStatus?
    var maxLines = 3
    var reader: (() -> TVDescriptionView)?

    @FocusState private var focused: Bool
    @State private var reading = false

    private var lines: Int { max(1, maxLines - (status == nil ? 0 : 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reader {
                // The clamped label sets the available height. Measuring just
                // one more line detects overflow even for very long overviews.
                text(lines).hidden().overlay(alignment: .topLeading) {
                    ViewThatFits(in: .vertical) {
                        text(lines + 1)
                        expandButton
                    }
                }
                .fullScreenCover(isPresented: $reading, onDismiss: { focused = true }, content: reader)
            } else {
                text(lines)
            }
            if let status {
                DescriptionTranslationStatusLabel(status: status, fontSize: 21)
            }
        }
        .frame(maxWidth: TVDetailLayout.heroContentWidth, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: status)
    }

    private func text(_ limit: Int) -> some View {
        Text(overview)
            .font(.system(size: 26))
            .foregroundStyle(.white.opacity(focused ? 1 : 0.92))
            .lineSpacing(4)
            .lineLimit(limit)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(status == .translating ? 0.5 : 1)
    }

    private var expandButton: some View {
        Button { reading = true } label: {
            HStack(spacing: 18) {
                text(lines)
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(.white.opacity(focused ? 1 : 0.75))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(SynopsisButtonStyle(focused: focused))
        .focused($focused)
        .accessibilityHint(Text(.detailOverviewMore))
    }
}

private struct SynopsisButtonStyle: ButtonStyle {
    let focused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.black.opacity(0.3))
                    .strokeBorder(.white.opacity(0.55), lineWidth: 2)
                    .padding(.vertical, -6)
                    .opacity(focused ? 1 : 0)
                    .animation(.easeOut(duration: SiloTheme.fastDuration), value: focused)
            }
            .scaleEffect(configuration.isPressed ? 0.99 : 1)
            .focusEffectDisabled()
    }
}
#endif
