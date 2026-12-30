#if os(tvOS)
import SwiftUI

/// The chapters of a film or an episode, opened at the one that plays.
struct TVPlayerChapterRow: View {
    let viewModel: PlayerViewModel
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    @State private var current: Int?
    @Environment(\.locale) private var locale

    var body: some View {
        TVPlayerCardRow(start: current.map(target)) {
            ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                TVPlayerPictureCard(
                    title: chapter.title ?? AppLanguage.string(
                        .optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale
                    ),
                    caption: index == current ? AppLanguage.string(.playerChaptersA11YNowPlaying, locale: locale) : nil,
                    badge: PlayerTimeFormatter.formatHMS(chapter.time), isCurrent: index == current
                ) {
                    viewModel.jumpToChapter(at: chapter.time)
                    viewModel.dismissControls()
                } picture: {
                    TVPlayerChapterPicture(time: chapter.time, number: index + 1, previews: viewModel.chapterPreviews)
                }
                .focused(focus, equals: target(index))
                .id(target(index))
            }
        }
        .mediaLayoutDirection()
        .background { reader }
    }

    /// Keeps the playback clock out of the row's body.
    private var reader: some View {
        CurrentChapterReader(viewModel: viewModel, index: $current)
    }

    private func target(_ index: Int) -> TVPlayerShelfFocus { TVPlayerShelfFocus(row: .chapters, item: String(index)) }
}

private struct CurrentChapterReader: View {
    let viewModel: PlayerViewModel
    @Binding var index: Int?

    var body: some View {
        let current = viewModel.chapters.lastIndex { $0.time <= viewModel.currentTime }
        Color.clear.accessibilityHidden(true).onChange(of: current, initial: true) { _, now in index = now }
    }
}

private struct TVPlayerChapterPicture: View {
    let time: Double
    let number: Int
    let previews: ServerTrickplaySheets?
    @State private var isVisible = false
    @State private var picture: CGImage?

    private struct Key: Equatable {
        let time: Double
        let sheets: ObjectIdentifier?
    }

    var body: some View {
        ZStack {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(white: 0.27), Color(white: 0.1)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Text(verbatim: LocaleFormat.integer(number)).font(.system(size: 48, weight: .bold, design: .rounded))
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isVisible = $0 }
        .task(id: Key(time: time, sheets: isVisible ? previews.map(ObjectIdentifier.init) : nil)) {
            guard isVisible, let previews, picture == nil else { return }
            let image = await previews.chapterThumbnail(at: time)
            if !Task.isCancelled { picture = image }
        }
    }
}

/// The next episodes, or what else is on deck.
struct TVPlayerUpNextRow: View {
    let viewModel: PlayerViewModel
    let episodes: [PlayerNextUpEpisode]
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    @Environment(\.locale) private var locale

    var body: some View {
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        TVPlayerCardRow {
            if !episodes.isEmpty {
                ForEach(episodes, id: \.contentId) { episode in
                    TVPlayerPictureCard(
                        title: episode.title, caption: episode.episodeLabel,
                        badge: episode.runtime.flatMap { MediaTextFormatting.runtime(minutes: $0, locale: locale) }
                    ) {
                        viewModel.dismissControls()
                        viewModel.playUpcomingEpisode(episode)
                    } picture: {
                        artwork(episode.hidesArtwork(using: spoilers) ? nil : episode.stillUrl, episode.stillThumbhash)
                    }
                    .focused(focus, equals: target(episode.contentId))
                    .id(target(episode.contentId))
                }
            } else {
                ForEach(viewModel.nextUpCarouselItems) { item in
                    TVPlayerPictureCard(
                        title: item.seriesTitle ?? item.title,
                        caption: item.seasonNumber.flatMap { season in
                            item.episodeNumber.map { EpisodeLabel.code(season: season, episode: $0, style: .caption, locale: locale) }
                        }
                    ) {
                        viewModel.dismissControls()
                        viewModel.playOnDeckItemNow(item)
                    } picture: { artwork(item.artworkUrl, item.artworkThumbhash) }
                    .focused(focus, equals: target(item.contentId))
                    .id(target(item.contentId))
                }
            }
        }
    }

    private func target(_ id: String) -> TVPlayerShelfFocus { TVPlayerShelfFocus(row: .upNext, item: id) }

    @ViewBuilder private func artwork(_ url: String?, _ thumbhash: String?) -> some View {
        if let url {
            AsyncImageView(url: url, thumbhash: thumbhash, targetSize: CGSize(width: 300, height: 169))
        } else {
            // A spoiler stays a blur.
            ThumbhashImage(thumbhash: thumbhash)
        }
    }
}
#endif
