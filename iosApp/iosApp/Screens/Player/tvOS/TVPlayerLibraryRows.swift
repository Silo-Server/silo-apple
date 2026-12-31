#if os(tvOS)
import SwiftUI

/// The chapters of a film or an episode, opened at the one that plays.
struct TVPlayerChapterRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.current == new.current }

    let viewModel: PlayerViewModel
    let current: Int?
    let focus: FocusState<TVPlayerShelfRow?>.Binding
    let place: TVPlayerCollectionPlace
    let onMove: () -> Void
    @State private var hadPictures = false
    @Environment(\.locale) private var locale

    /// Without any picture, cards of text say as much in less room. The server
    /// may make the first one while the title plays. The cards don't change
    /// size under the viewer: that waits until they have left the rows.
    private var hasPictures: Bool {
        guard focus.wrappedValue == nil else { return hadPictures }
        return viewModel.chapterPreviews != nil || viewModel.chapters.contains { $0.thumbnailUrl != nil }
    }

    var body: some View {
        let hasPictures = hasPictures
        TVPlayerCollection(
            shape: .row(card: hasPictures ? TVPlayerPictureCell.size : TVPlayerTextCell.size),
            items: viewModel.chapters.enumerated().map { item($1, at: $0, hasPictures: hasPictures) },
            start: current.map(String.init), place: place, onFocus: { _ in onMove() },
            onSelect: { id in
                guard let index = Int(id), viewModel.chapters.indices.contains(index) else { return }
                viewModel.jumpToChapter(at: viewModel.chapters[index].time)
                viewModel.dismissControls()
            }
        )
        // The cells are as large as the cards.
        .id(hasPictures)
        .onChange(of: hasPictures, initial: true) { _, now in hadPictures = now }
        .onAppear { viewModel.renewChapterPictures() }
        .focused(focus, equals: .chapters)
        .mediaLayoutDirection()
    }

    private func item(_ chapter: PlayerChapterInfo, at index: Int, hasPictures: Bool) -> TVPlayerItem {
        let title = chapter.title ?? AppLanguage.string(
            .optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale
        )
        let time = PlayerTimeFormatter.formatHMS(chapter.time)
        let caption = index == current ? AppLanguage.string(.playerChaptersA11YNowPlaying, locale: locale) : nil
        return TVPlayerItem(id: String(index), content: hasPictures ? .picture(TVPlayerPictureFace(
            title: title, caption: caption, badge: time, isCurrent: index == current,
            artwork: .chapter(chapter, viewModel.chapterPreviews.map(TVPlayerChapterPreviews.init))
        )) : .text(title: title, time: time, caption: caption))
    }
}

/// What a picture card shows, also while it loads or when there is none.
struct TVPlayerArtwork: View {
    let artwork: TVPlayerPictureFace.Artwork

    var body: some View {
        switch artwork {
        case .chapter(let chapter, let previews):
            TVPlayerChapterPicture(chapter: chapter, previews: previews?.sheets)
        case .image(let url?, let thumbhash):
            AsyncImageView(url: url, thumbhash: thumbhash, targetSize: CGSize(width: 300, height: 169))
        case .image(nil, let thumbhash):
            // A spoiler stays a blur.
            ThumbhashImage(thumbhash: thumbhash)
        }
    }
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
    /// The previews it was taken from. Another edition has its own.
    @State private var source: ObjectIdentifier?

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
                let id = previews.map(ObjectIdentifier.init)
                if source != id { picture = nil }
                guard let previews, picture == nil else { return }
                let image = await previews.chapterThumbnail(at: chapter.time)
                guard !Task.isCancelled else { return }
                picture = image
                source = id
            }
        }
    }
}

/// How the player names an episode it can switch to: "E3", or "S2 E1" when
/// that is not the season playing.
struct TVPlayerEpisodeName: Equatable {
    /// Nil for a film, which has only its title.
    let mark: String?
    let spoken: String?
    let title: String

    init(
        title: String, season: Int?, episode: Int?, end: Int? = nil, playingSeason: Int?,
        labels: String? = nil, airDate: String? = nil, locale: Locale
    ) {
        self.title = title
        guard let season, let episode, episode > 0 else {
            mark = nil
            spoken = nil
            return
        }
        // A series named by date has made-up numbers.
        if let date = EpisodeLabel.airDate(labels: labels, airDate: airDate, locale: locale) {
            mark = date
            spoken = date
            return
        }
        let isRange = (end ?? 0) > episode
        mark = playingSeason == season && !isRange
            ? AppLanguage.string(.calendarEpisodeShort(LocaleFormat.codeNumber(episode)), locale: locale)
            : EpisodeLabel.code(season: season, episode: episode, end: end, style: isRange ? .dotted : .spaced, locale: locale)
        spoken = EpisodeLabel.code(season: season, episode: episode, end: end, style: .spoken, locale: locale)
    }

    init(_ episode: PlayerNextUpEpisode, playingSeason: Int?, locale: Locale) {
        self.init(
            title: episode.shownTitle ?? "", season: episode.isEpisode ? episode.seasonNumber : nil, episode: episode.episodeNumber,
            end: episode.episodeNumberEnd, playingSeason: playingSeason,
            labels: episode.episodeLabels, airDate: episode.airDate, locale: locale
        )
    }
}

/// The way back from a title picked by mistake.
struct TVTitleReturn {
    static let seconds = 30.0
    let detail: WatchDetail
    let fileId: Int?
    let libraryId: Int?
    let position: Double?

    /// "E1", "S1 E8" from another season, or the title of another series or film.
    func name(playing: WatchDetail?, locale: Locale) -> String {
        if let series = detail.seriesId, series == playing?.seriesId, let mark = TVPlayerEpisodeName(
            title: detail.title, season: detail.seasonNumber, episode: detail.episodeNumber,
            playingSeason: playing?.seasonNumber, labels: detail.episodeLabels, airDate: detail.airDate, locale: locale
        ).mark { return mark }
        let title = detail.seriesTitle ?? detail.title
        // The button stands in a row with five others and the skip pill.
        return title.count > 18 ? title.prefix(17).trimmingCharacters(in: .whitespaces) + "…" : title
    }
}

/// The next episodes, or what else is on deck.
struct TVPlayerUpNextRow: View, Equatable {
    nonisolated static func == (old: Self, new: Self) -> Bool { old.episodes == new.episodes }

    let viewModel: PlayerViewModel
    let episodes: [PlayerNextUpEpisode]
    let focus: FocusState<TVPlayerShelfRow?>.Binding
    let place: TVPlayerCollectionPlace
    let onMove: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        TVPlayerCollection(
            shape: .row(card: TVPlayerEpisodeCell.size), items: items, start: nil, place: place,
            onFocus: { _ in onMove() },
            onSelect: { id in
                viewModel.dismissControls()
                viewModel.switchTitle {
                    if let episode = episodes.first(where: { $0.contentId == id }) {
                        viewModel.playUpcomingEpisode(episode)
                    } else if let item = viewModel.nextUpCarouselItems.first(where: { $0.contentId == id }) {
                        viewModel.playOnDeckItemNow(item)
                    }
                }
            }
        )
        .focused(focus, equals: .upNext)
    }

    private var items: [TVPlayerItem] {
        let spoilers = EpisodeSpoilerPreferences.shared.settings
        guard episodes.isEmpty else {
            return episodes.map { episode in
                TVPlayerItem(id: episode.contentId, content: .episode(TVPlayerEpisodeFace(
                    name: TVPlayerEpisodeName(episode, playingSeason: viewModel.playingSeason, locale: locale),
                    runtime: episode.runtime.flatMap { MediaTextFormatting.runtime(minutes: $0, locale: locale) },
                    artwork: .image(
                        url: episode.hidesArtwork(using: spoilers) ? nil : episode.stillUrl, thumbhash: episode.stillThumbhash
                    )
                )))
            }
        }
        return viewModel.nextUpCarouselItems.map { item in
            TVPlayerItem(id: item.contentId, content: .episode(TVPlayerEpisodeFace(
                // Of other series, so "E3" alone would say too little.
                name: TVPlayerEpisodeName(
                    title: item.seriesTitle ?? item.title, season: item.seasonNumber, episode: item.episodeNumber,
                    playingSeason: nil, labels: item.sectionItem.episodeLabels, airDate: item.sectionItem.airDate, locale: locale
                ),
                runtime: item.durationSeconds.flatMap { $0 >= 60 ? MediaTextFormatting.runtime(minutes: Int($0 / 60), locale: locale) : nil },
                artwork: .image(url: item.hidesArtwork(using: spoilers) ? nil : item.artworkUrl, thumbhash: item.artworkThumbhash)
            )))
        }
    }
}
#endif
