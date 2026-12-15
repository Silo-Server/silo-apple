import SwiftUI

/// "2 episodes" with a stack mark, on the metadata line of an episode card or
/// page whose video holds several consecutive episodes. See `EpisodeRange`.
struct EpisodeRangeTag: View {
    let text: String
    var font: Font = .caption.weight(.medium)
    /// Nil inherits the surrounding style (the tvOS card's focus colors).
    var color: Color? = .siloSecondaryText

    @ViewBuilder
    var body: some View {
        if let color {
            tag.foregroundStyle(color)
        } else {
            tag
        }
    }

    private var tag: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "square.stack")
                .accessibilityHidden(true)
        }
        .labelStyle(EpisodeRangeTagLabelStyle())
        .font(font)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct EpisodeRangeTagLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}
