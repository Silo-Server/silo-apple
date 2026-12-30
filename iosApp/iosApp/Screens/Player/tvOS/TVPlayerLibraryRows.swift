#if os(tvOS)
import SwiftUI

/// The chapters of a film or an episode, opened at the one that plays.
struct TVPlayerChapterRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.current == new.current }

    let viewModel: PlayerViewModel
    let current: Int?
    let focus: FocusState<TVPlayerShelfFocus?>.Binding
    @Environment(\.locale) private var locale

    var body: some View {
        // Without any picture, cards of text say as much in less room.
        let hasPictures = viewModel.chapterPreviews != nil || viewModel.chapters.contains { $0.thumbnailUrl != nil }
        let playing = AppLanguage.string(.playerChaptersA11YNowPlaying, locale: locale)
        TVPlayerCardRow(start: current.map(target)) {
            ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                let title = chapter.title ?? AppLanguage.string(
                    .optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale
                )
                let time = PlayerTimeFormatter.formatHMS(chapter.time)
                let caption = index == current ? playing : nil
                let play = {
                    viewModel.jumpToChapter(at: chapter.time)
                    viewModel.dismissControls()
                }
                Group {
                    if hasPictures {
                        TVPlayerPictureCard(
                            title: title, caption: caption, badge: time, isCurrent: index == current, action: play
                        ) {
                            TVPlayerChapterPicture(chapter: chapter, previews: viewModel.chapterPreviews)
                        }
                    } else {
                        TVPlayerTextCard(title: title, time: time, caption: caption, action: play)
                    }
                }
                .focused(focus, equals: target(index))
                .id(target(index))
            }
        }
        .mediaLayoutDirection()
    }

    private func target(_ index: Int) -> TVPlayerShelfFocus { TVPlayerShelfFocus(row: .chapters, item: String(index)) }
}

struct CurrentChapterReader: View {
    let viewModel: PlayerViewModel
    @Binding var index: Int?

    var body: some View {
        let current = viewModel.chapters.lastIndex { $0.time <= viewModel.currentTime }
        Color.clear.accessibilityHidden(true).onChange(of: current, initial: true) { _, now in index = now }
    }
}

/// The server's picture of a chapter, or the nearest one of its timeline previews.
private struct TVPlayerChapterPicture: View {
    let chapter: PlayerChapterInfo
    let previews: ServerTrickplaySheets?
    @State private var picture: CGImage?

    var body: some View {
        if let url = chapter.thumbnailUrl, !url.isEmpty {
            AsyncImageView(
                url: url, thumbhash: chapter.thumbnailThumbhash, targetSize: CGSize(width: 300, height: 169),
                placeholderSymbol: nil
            )
        } else {
            ZStack {
                LinearGradient(colors: [Color(white: 0.2), Color(white: 0.1)], startPoint: .top, endPoint: .bottom)
                if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill() }
            }
            .task(id: previews.map(ObjectIdentifier.init)) {
                guard let previews, picture == nil else { return }
                let image = await previews.chapterThumbnail(at: chapter.time)
                if !Task.isCancelled { picture = image }
            }
        }
    }
}

/// The next episodes, or what else is on deck.
struct TVPlayerUpNextRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.episodes == new.episodes }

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
