import SwiftUI

/// Chapter rows for a native `Menu` (iOS Playback and the Mac
/// control bar), the current chapter checked. Reads the clock for the
/// checkmark, so it is kept out of the controls' own body.
struct PlayerChapterMenuItems: View {
    let viewModel: PlayerViewModel
    var onChoose: (() -> Void)?
    @Environment(\.locale) private var locale

    var body: some View {
        // By identity: chapter indexes can skip numbers, so a position in
        // the list is not a chapter index.
        let current = viewModel.chapters.last { $0.time <= viewModel.currentTime }
        ForEach(viewModel.chapters) { chapter in
            Button {
                viewModel.jumpToChapter(at: chapter.time)
                onChoose?()
            } label: {
                if current?.id == chapter.id {
                    Label {
                        Text(title(chapter))
                        Text(PlayerTimeFormatter.formatHMS(chapter.time))
                    } icon: {
                        Image(systemName: "checkmark")
                    }
                } else {
                    Text(title(chapter))
                    Text(PlayerTimeFormatter.formatHMS(chapter.time))
                }
            }
        }
    }

    private func title(_ chapter: PlayerChapterInfo) -> String {
        let number = LocaleFormat.integer(chapter.index + 1, locale: locale)
        let title = chapter.title.map { AppLanguage.isolated($0) }
            ?? AppLanguage.string(.optionsChapterNumbered(number), locale: locale)
        return "\(number).  \(title)"
    }
}
