#if !os(tvOS)
import Foundation

/// A token in the hero's facts row, joined by middle dots.
enum PhoneHeroFactToken: Hashable {
    case text(String)
}

/// Builds the eyebrow / source / facts / starring strings shown by the
/// phone hero from an `ItemDetail`. Mirrors `TVHeroMetadata` — the same
/// editorial logic, just exposed under an iOS-only namespace so the
/// tvOS surface doesn't leak across.
enum PhoneHeroMetadata {

    // MARK: - Source row

    static func movieSourceTokens(
        from detail: ItemDetail,
        locale: Locale = AppLanguage.displayedLocale
    ) -> [String] {
        if detail.type == "episode" {
            var tokens: [String] = []
            if let label = episodeNumberLabel(from: detail, locale: locale) { tokens.append(label) }
            if let genres = detail.genres, !genres.isEmpty {
                tokens.append(genres.prefix(1).joined(separator: ", "))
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

    static func movieFactsLine(from detail: ItemDetail, version selectedVersion: FileVersion? = nil) -> [PhoneHeroFactToken] {
        var tokens: [PhoneHeroFactToken] = []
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
    ) -> [PhoneHeroFactToken] {
        var tokens: [PhoneHeroFactToken] = []
        if let year = detail.year, year > 0 { tokens.append(.text(LocaleFormat.integer(year, locale: locale))) }
        let count = seasons.librarySeasonCount
        if count > 0 {
            tokens.append(.text(AppLanguage.string(.catalogSeasons(count), locale: locale)))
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

    static func creditText(
        from detail: ItemDetail,
        locale: Locale = AppLanguage.displayedLocale
    ) -> String? {
        if detail.type == "movie" {
            let directors = detail.crew?
                .filter { $0.job?.caseInsensitiveCompare("Director") == .orderedSame }
                .map(\.name) ?? []
            guard !directors.isEmpty else { return nil }
            return AppLanguage.string(.detailDirectedBy(directors.prefix(2).joined(separator: ", ")), locale: locale)
        }
        if detail.type == "episode" { return nil }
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
#endif
