#if os(tvOS)
import SwiftUI

// MARK: - Chapters pane

struct HUDChaptersPane: View {
    let viewModel: PlayerViewModel
    let onSelect: () -> Void

    @Environment(\.locale) private var locale

    /// Updated by `HUDCurrentChapterIndexReader` only when the chapter changes,
    /// so the list doesn't re-render on every playback clock tick.
    @State private var currentIndex: Int?

    var body: some View {
        HUDPaneColumn(.optionsChapters) {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                        HUDChapterRow(
                            number: index + 1,
                            title: chapter.title ?? AppLanguage.string(.optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale),
                            time: PlayerTimeFormatter.formatHMS(chapter.time),
                            isCurrent: currentIndex == index
                        ) {
                            viewModel.jumpToChapter(at: chapter.time)
                            onSelect()
                        }
                    }
                }
            }
        }
        .focusSection()
        .background {
            HUDCurrentChapterIndexReader(viewModel: viewModel, index: $currentIndex)
        }
    }
}

/// Non-focusable reader that observes `currentTime` in its own body and
/// forwards the current chapter index only when it changes.
struct HUDCurrentChapterIndexReader: View {
    let viewModel: PlayerViewModel
    @Binding var index: Int?

    var body: some View {
        let current = viewModel.chapters.lastIndex(where: { $0.time <= viewModel.currentTime })
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, newValue in
                index = newValue
            }
    }
}

struct HUDChapterRow: View {
    let number: Int
    let title: String
    let time: String
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HUDChapterRowLabel(number: number, title: title, time: time, isCurrent: isCurrent)
        }
        .buttonStyle(HUDRowButtonStyle(cornerRadius: 8))
        .accessibilityLabel(title)
        .accessibilityValue(isCurrent ? Text(.playerHudCurrentlyPlaying) : Text(verbatim: ""))
    }
}

struct HUDChapterRowLabel: View {
    let number: Int
    let title: String
    let time: String
    let isCurrent: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 16) {
            Text(verbatim: LocaleFormat.localized(String(format: "%02d", number)))
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .foregroundStyle(isFocused ? .black.opacity(0.55) : .white.opacity(0.55))
                .monospacedDigit()
                .frame(width: 44, alignment: .leading)

            Text(title)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(isFocused ? .black : .white)
                .lineLimit(1)

            Spacer(minLength: 12)

            if isCurrent {
                Image(systemName: "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isFocused ? .black.opacity(0.8) : .white.opacity(0.8))
            }

            Text(time)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isFocused ? .black.opacity(0.65) : .white.opacity(0.65))
                .monospacedDigit()
        }
    }
}
#endif
