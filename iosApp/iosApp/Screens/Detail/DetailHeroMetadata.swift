import Foundation

/// A token in the hero's facts row, joined by middle dots.
enum DetailHeroFactToken: Hashable {
    case text(String)
}

/// Builds the eyebrow, source, facts and credit strings the detail heroes
/// show (`PhoneDetailHero` on iPhone, iPad and Mac, `TVDetailHero` on Apple
/// TV) from an `ItemDetail`, so the platforms share one set of editorial
/// rules.
enum DetailHeroMetadata {

    // MARK: - Source row

    /// An episode's season and episode, then (unless `includesEpisodeGenre`
    /// is off, as on Apple TV, whose hero has less room) its lead genre; a
    /// movie's first two genres.
    static func movieSourceTokens(
        from detail: ItemDetail,
        includesEpisodeGenre: Bool = true,
        locale: Locale = AppLanguage.displayedLocale
    ) -> [String] {
        if detail.type == "episode" {
            var tokens: [String] = []
            if let label = episodeNumberLabel(from: detail, locale: locale) { tokens.append(label) }
            if includesEpisodeGenre, let genre = detail.genres?.first {
                tokens.append(genre)
            }
            return tokens
        }
        if let genres = detail.genres, !genres.isEmpty {
            return [genres.prefix(2).joined(separator: ", ")]
        }
        return []
    }

    static func seriesSourceTokens(from detail: ItemDetail) -> [String] {
        if let genres = detail.genres, !genres.isEmpty {
            return [genres.prefix(2).joined(separator: ", ")]
        }
        return []
    }

    static func contentRatingChip(from detail: ItemDetail) -> String? {
        guard let rating = detail.contentRating?
            .trimmingCharacters(in: .whitespaces), !rating.isEmpty
        else { return nil }
        return rating
    }

    // MARK: - Facts row

    static func movieFactsLine(from detail: ItemDetail, version selectedVersion: FileVersion? = nil) -> [DetailHeroFactToken] {
        var tokens: [DetailHeroFactToken] = []
        if detail.type == "episode",
           let airDate = DetailDateFormatting.abbreviatedDate(detail.airDate) {
            tokens.append(.text(airDate))
        } else if let year = detail.year, year > 0 {
            tokens.append(.text(LocaleFormat.integer(year)))
        }
        let runtime = SelectedMediaRuntime.minutes(detail: detail, selectedVersion: selectedVersion)
        if let runtimeText = MediaTextFormatting.runtime(minutes: runtime) {
            tokens.append(.text(runtimeText))
        }
        return tokens
    }

    /// `seasons` is the season list the page loaded from the library; the
    /// count stays off the line until it arrives.
    static func seriesFactsLine(
        from detail: ItemDetail,
        seasons: [Season],
        locale: Locale = AppLanguage.displayedLocale
    ) -> [DetailHeroFactToken] {
        var tokens: [DetailHeroFactToken] = []
        if let year = detail.year, year > 0 { tokens.append(.text(LocaleFormat.integer(year, locale: locale))) }
        let count = seasons.librarySeasonCount
        if count > 0 {
            tokens.append(.text(AppLanguage.string(.catalogSeasons(count), locale: locale)))
        }
        return tokens
    }

    /// A series page's focused episode: its air date and the runtime of the
    /// selected version, once the episode's playback detail has loaded.
    static func seriesEpisodeFactsLine(
        episode: EpisodeListItem,
        playbackDetail: ItemDetail?,
        selectedVersion: FileVersion?
    ) -> [DetailHeroFactToken] {
        var tokens: [DetailHeroFactToken] = []
        if let airDate = DetailDateFormatting.abbreviatedDate(episode.airDate) {
            tokens.append(.text(airDate))
        }
        let runtime = playbackDetail.flatMap {
            SelectedMediaRuntime.minutes(detail: $0, selectedVersion: selectedVersion)
        } ?? episode.runtime
        if let runtimeText = MediaTextFormatting.runtime(minutes: runtime) {
            tokens.append(.text(runtimeText))
        }
        return tokens
    }

    // MARK: - Eyebrow

    static func eyebrow(
        from detail: ItemDetail,
        locale: Locale = AppLanguage.displayedLocale
    ) -> String? {
        if detail.type == "episode" {
            if let seriesTitle = detail.seriesTitle?
                .trimmingCharacters(in: .whitespaces), !seriesTitle.isEmpty {
                return seriesTitle
            }
        }
        // A series' airing state is `show_status`; `status` is the catalog
        // item's own state and is usually empty for series.
        if detail.type == "series",
           let status = [detail.showStatus, detail.status]
            .compactMap({ $0?.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty }) {
            switch status.lowercased() {
            case "continuing", "returning series", "returning":
                return AppLanguage.string(.detailSeriesStatusContinuing, locale: locale)
            case "ended":
                return AppLanguage.string(.detailSeriesStatusEnded, locale: locale)
            case "in production":
                return AppLanguage.string(.detailSeriesStatusInProduction, locale: locale)
            default: break
            }
        }
        return nil
    }

    // MARK: - Credits

    /// "Directed by" for a movie, "Starring" for the rest. An episode's
    /// cast shows only with `includesEpisodeCast` (Apple TV); the iPhone
    /// page leaves it to the Cast rail.
    static func creditText(
        from detail: ItemDetail,
        includesEpisodeCast: Bool = false,
        locale: Locale = AppLanguage.displayedLocale
    ) -> String? {
        if detail.type == "movie" {
            let directors = detail.crew?
                .filter { $0.job?.caseInsensitiveCompare("Director") == .orderedSame }
                .map(\.name) ?? []
            guard !directors.isEmpty else { return nil }
            return AppLanguage.string(.detailDirectedBy(directors.prefix(2).joined(separator: ", ")), locale: locale)
        }
        if SiloMediaType.isEpisode(detail.type), !includesEpisodeCast { return nil }
        guard let cast = detail.cast, !cast.isEmpty else { return nil }
        return AppLanguage.string(.detailStarring(cast.prefix(3).map(\.name).joined(separator: ", ")), locale: locale)
    }

    // MARK: - Title parts

    /// Splits "Monarch: Legacy of Monsters" into ("Monarch", "Legacy of
    /// Monsters") so the hero can stack a heavier primary line over a
    /// lighter subtitle.
    static func splitTitle(_ raw: String) -> (primary: String, subtitle: String?) {
        let separators: [String] = [": ", " — ", " – ", " - "]
        for sep in separators {
            if let range = raw.range(of: sep) {
                let head = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let tail = String(raw[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !head.isEmpty, !tail.isEmpty {
                    return (head, tail)
                }
            }
        }
        return (raw, nil)
    }

    // MARK: - Helpers

    private static func episodeNumberLabel(from detail: ItemDetail, locale: Locale) -> String? {
        // A date-labeled series (sports): the facts line shows the air date,
        // which replaces the synthetic season and episode numbers.
        if EpisodeLabel.isNamedByDate(labels: detail.episodeLabels, airDate: detail.airDate) {
            return nil
        }
        let seasonPart: String?
        if let season = detail.seasonNumber {
            seasonPart = AppLanguage.string(
                season == 0 ? .detailSpecials : .detailSeason(LocaleFormat.integer(season)),
                locale: locale
            )
        } else {
            seasonPart = nil
        }
        let episode = detail.episodeNumber.flatMap { n in n > 0 ? n : nil }

        switch (seasonPart, episode) {
        case let (.some(s), .some(e)): return AppLanguage.string(.detailEpisodeEyebrow(s, LocaleFormat.integer(e, locale: locale)), locale: locale)
        case let (.some(s), .none):    return s
        case let (.none, .some(e)):    return AppLanguage.string(.detailEpisode(LocaleFormat.integer(e, locale: locale)), locale: locale)
        case (.none, .none):           return nil
        }
    }
}
