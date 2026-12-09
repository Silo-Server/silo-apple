import Foundation
import TVServices

/// Top Shelf content provider for the Apple TV Home Screen.
///
/// tvOS invokes this out-of-process when the Silo app icon is
/// focused. We have a tight budget (a few seconds) to return content
/// before the system falls back to the static top-shelf image.
///
/// Content model: three poster-shape sections — Continue Watching and
/// Next Up, sorted most-recently-progressed first, then the recommended
/// movies in the Recommendations screen's order. Selecting a tile
/// opens the main app at the detail screen via the `silo://item/`
/// URL scheme; pressing Play on the Siri remote jumps straight to
/// playback via `silo://play/`.
final class ContentProvider: TVTopShelfContentProvider {

    private static let timestampFormatter = ISO8601DateFormatter()
    /// Home rows can hold 100 items. The shelf shows the most recent ones,
    /// and each episode's series costs a poster request inside the budget.
    private static let maxItemsPerCollection = 20

    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        let defaults = SharedStorage.suite
        defaults.set(
            Self.timestampFormatter.string(from: Date()),
            forKey: SharedStorage.topShelfLastRunAtKey
        )

        let client = TopShelfHTTPClient()
        guard client.isPersonalizedContentAllowed else {
            Self.recordProfileSelectionRequired(in: defaults)
            return nil
        }
        guard let http = client.authenticated() else {
            defaults.set(
                "fetch-failed: \(TopShelfHTTPClient.Error.notAuthenticated)",
                forKey: SharedStorage.topShelfLastStatusKey
            )
            return nil
        }
        // The profile's last confirmed spoiler answer, cached by the app. Read
        // with the credentials, before any request suspends.
        let hidesEpisodeStills = EpisodeSpoilerCache.hidesImages(
            scope: AccountScope.current(defaults: SharedDefaults(suite: defaults)),
            in: defaults
        )
        let response: TopShelfSectionsResponse
        let imageSizeQuery = await http.fetchImageSizeQuery()
        // Optional: the shelf still shows the Home rows when this read fails.
        async let recommendations = try? http.fetchRecommendations(imageSizeQuery: imageSizeQuery)
        do {
            response = try await http.fetchHomeSections(imageSizeQuery: imageSizeQuery)
        } catch {
            defaults.set(
                "fetch-failed: \(error)",
                forKey: SharedStorage.topShelfLastStatusKey
            )
            return nil
        }

        let cwItems = items(from: response, matching: TopShelfRow.isContinueWatching)
        let nuItems = items(from: response, matching: TopShelfRow.isNextUp)
        let recItems = await recommendations?.movies(
            excluding: Set((cwItems + nuItems).map(\.contentId)),
            limit: Self.maxItemsPerCollection
        ) ?? []
        let seriesPosters = await fetchSeriesPosters(
            for: cwItems + nuItems,
            using: http,
            imageSizeQuery: imageSizeQuery
        )
        // The profile policy can expire, or the account or profile change,
        // while the requests above are in flight; never publish one
        // profile's shelf after that.
        guard http.isCurrentScope else {
            Self.recordProfileSelectionRequired(in: defaults)
            return nil
        }

        let continueWatching = collection(
            title: AppLanguage.string(.homeSectionContinueWatching),
            items: cwItems,
            seriesPosters: seriesPosters,
            hidesEpisodeStills: hidesEpisodeStills
        )
        let nextUp = collection(
            title: AppLanguage.string(.homeSectionNextUp),
            items: nuItems,
            seriesPosters: seriesPosters,
            hidesEpisodeStills: hidesEpisodeStills
        )
        let recommendedMovies = collection(
            title: AppLanguage.string(.homeSectionDiscoverRecommendedMovies),
            items: recItems,
            seriesPosters: seriesPosters,
            hidesEpisodeStills: hidesEpisodeStills
        )

        let collections = [continueWatching, nextUp, recommendedMovies].compactMap { $0 }
        let cwCount = continueWatching?.items.count ?? 0
        let nuCount = nextUp?.items.count ?? 0
        let recCount = recommendedMovies?.items.count ?? 0
        defaults.set(
            "ok: sections=\(response.sections.count) failed=\(response.failedSectionCount) cw=\(cwCount) nu=\(nuCount) rec=\(recCount) types=\(response.sections.map(\.sectionType).joined(separator: ","))",
            forKey: SharedStorage.topShelfLastStatusKey
        )
        guard !collections.isEmpty else { return nil }

        return TVTopShelfSectionedContent(sections: collections)
    }

    private static func recordProfileSelectionRequired(in defaults: UserDefaults) {
        defaults.set("profile-selection-required", forKey: SharedStorage.topShelfLastStatusKey)
    }

    // MARK: - Series / season poster lookup

    /// Cache of the best poster URL to show for each episode, keyed by
    /// (seriesId, seasonNumber). We prefer the season's own poster; if
    /// the season has no poster (or the seasons call fails), we fall
    /// back to the series poster. Episodes whose series has neither
    /// fall back at render time to their original item poster.
    private struct EpisodePosters {
        var seasonPoster: [SeriesSeasonKey: String] = [:]
        var seriesPoster: [String: String] = [:]

        func lookup(seriesId: String?, seasonNumber: Int?) -> String? {
            guard let seriesId else { return nil }
            if let seasonNumber,
               let poster = seasonPoster[SeriesSeasonKey(seriesId: seriesId, seasonNumber: seasonNumber)] {
                return poster
            }
            return seriesPoster[seriesId]
        }
    }

    private struct SeriesSeasonKey: Hashable {
        let seriesId: String
        let seasonNumber: Int
    }

    /// Issues one seasons fetch per unique series and only falls back to
    /// the item-detail endpoint when a series has no season-level poster.
    /// For a typical Continue Watching / Next Up payload (2–5 unique
    /// series with season posters on most) this halves the request count
    /// inside the Top Shelf's tight time budget. Individual series errors
    /// are swallowed — a missing poster means the episode renders its own
    /// still instead.
    private func fetchSeriesPosters(
        for items: [TopShelfItem],
        using http: TopShelfHTTPClient,
        imageSizeQuery: [String: String]
    ) async -> EpisodePosters {
        // Cards that carry their season or series poster need no lookup.
        let seriesIds = Set(items.compactMap { item -> String? in
            guard item.isEpisode, item.cardShowPosterUrl == nil else { return nil }
            return item.seriesId
        })
        guard !seriesIds.isEmpty else { return EpisodePosters() }

        var posters = await withTaskGroup(
            of: (seriesId: String, seasons: TopShelfSeasonsResponse?).self
        ) { group in
            for seriesId in seriesIds {
                group.addTask {
                    (
                        seriesId,
                        try? await http.fetchSeasons(
                            seriesId: seriesId,
                            imageSizeQuery: imageSizeQuery
                        )
                    )
                }
            }
            var acc = EpisodePosters()
            for await (seriesId, seasons) in group {
                for season in seasons?.seasons ?? [] {
                    if let poster = season.posterUrl {
                        acc.seasonPoster[SeriesSeasonKey(
                            seriesId: seriesId,
                            seasonNumber: season.seasonNumber
                        )] = poster
                    }
                }
            }
            return acc
        }

        let seriesMissingPoster = seriesIds.filter { id in
            !posters.seasonPoster.keys.contains(where: { $0.seriesId == id })
        }
        guard !seriesMissingPoster.isEmpty else { return posters }

        await withTaskGroup(
            of: (seriesId: String, poster: String?).self
        ) { group in
            for seriesId in seriesMissingPoster {
                group.addTask {
                    (
                        seriesId,
                        (try? await http.fetchItemDetail(
                            contentId: seriesId,
                            imageSizeQuery: imageSizeQuery
                        ))?.posterUrl
                    )
                }
            }
            for await (seriesId, poster) in group {
                if let poster {
                    posters.seriesPoster[seriesId] = poster
                }
            }
        }
        return posters
    }

    // MARK: - Item construction

    private func items(
        from response: TopShelfSectionsResponse,
        matching predicate: (String) -> Bool
    ) -> [TopShelfItem] {
        Array(
            response.sections
                .filter { predicate($0.sectionType) }
                .flatMap { $0.items }
                .sorted { lhs, rhs in
                    sortKey(lhs) > sortKey(rhs)
                }
                .prefix(Self.maxItemsPerCollection)
        )
    }

    /// ISO-8601 `progressUpdatedAt` sorts naturally as a string (fixed-
    /// width year-first format), so lexicographic comparison is enough
    /// and avoids the cost of date parsing in the extension.
    private func sortKey(_ item: TopShelfItem) -> String {
        item.progressUpdatedAt ?? ""
    }

    private func collection(
        title: String,
        items: [TopShelfItem],
        seriesPosters: EpisodePosters,
        hidesEpisodeStills: Bool
    ) -> TVTopShelfItemCollection<TVTopShelfSectionedItem>? {
        guard !items.isEmpty else { return nil }
        let shelfItems = items.map {
            sectionedItem(from: $0, seriesPosters: seriesPosters, hidesEpisodeStills: hidesEpisodeStills)
        }
        let collection = TVTopShelfItemCollection(items: shelfItems)
        collection.title = title
        return collection
    }

    private func sectionedItem(
        from item: TopShelfItem,
        seriesPosters: EpisodePosters,
        hidesEpisodeStills: Bool
    ) -> TVTopShelfSectionedItem {
        let shelfItem = TVTopShelfSectionedItem(identifier: item.contentId)
        shelfItem.title = displayTitle(for: item)
        shelfItem.imageShape = .poster
        if let progress = item.playbackProgress {
            shelfItem.playbackProgress = progress
        }
        let posterString = posterURLString(
            for: item,
            seriesPosters: seriesPosters,
            hidesEpisodeStills: hidesEpisodeStills
        )
        if let posterString, let url = URL(string: posterString) {
            shelfItem.setImageURL(url, for: .screenScale1x)
            shelfItem.setImageURL(url, for: .screenScale2x)
        }
        shelfItem.displayAction = TVTopShelfAction(
            url: URL(string: "silo://item/\(item.contentId)")!
        )
        shelfItem.playAction = TVTopShelfAction(
            url: URL(string: "silo://play/\(item.contentId)")!
        )
        return shelfItem
    }

    /// For episodes, prefer the season poster; fall back to the series
    /// poster (from the card when the server sends them, else looked up);
    /// only use the item's own `posterUrl` as a last resort,
    /// because for episodes the server emits a 16:9 still which looks
    /// bad in a 2:3 poster tile, and which the profile may hide. Movies
    /// use their own poster directly.
    private func posterURLString(
        for item: TopShelfItem,
        seriesPosters: EpisodePosters,
        hidesEpisodeStills: Bool
    ) -> String? {
        if item.isEpisode, let poster = item.cardShowPosterUrl {
            return poster
        }
        if item.isEpisode,
           let poster = seriesPosters.lookup(
               seriesId: item.seriesId,
               seasonNumber: item.seasonNumber
           ) {
            return poster
        }
        return item.fallbackPosterUrl(hidingEpisodeStills: hidesEpisodeStills)
    }

    /// Episodes benefit from a "Series Name · S1E3" label instead of
    /// just the episode title. Movies use the bare title.
    private func displayTitle(for item: TopShelfItem) -> String {
        guard item.isEpisode,
              let seriesTitle = item.seriesTitle,
              let season = item.seasonNumber,
              let episode = item.episodeNumber else {
            return item.title
        }
        // A date-labeled series (sports): "Nov 20, 2026 · Lakers vs Kings",
        // since two games of one league can share a date; the league when
        // the game is untitled.
        if let date = EpisodeLabel.airDate(labels: item.episodeLabels, airDate: item.airDate) {
            let game = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return AppLanguage.string(.detailEpisodeCardTitle(date, AppLanguage.isolated(game.isEmpty ? seriesTitle : game)))
        }
        let code = EpisodeLabel.code(season: season, episode: episode, style: .tag)
        return "\(AppLanguage.isolated(seriesTitle)) · \(code)"
    }
}
