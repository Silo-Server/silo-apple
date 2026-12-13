import Foundation

/// How an episode is named wherever its season and episode numbers would
/// show: "S01E02", "S1 · E2", "Season 1 · Episode 2" and the other code
/// styles, or the episode's air date ("Nov 20, 2026") when its series labels
/// episodes by date.
///
/// A series the server marks `episode_labels: "air_date"` has synthetic
/// numbers: Sportarr numbers each league's events S<year>E<n>, so an NBA
/// game would read "S2026E296". Those numbers still sort the episodes and
/// drive next-up and playback; only the label changes. An undated episode
/// keeps its numbers. Mirrors `formatEpisodeLabel` in the web app's
/// `episodeCardLabels.ts`.
enum EpisodeLabel {
    /// The only `episode_labels` value; absent means the series uses numbers.
    static let airDateLabels = "air_date"

    /// The ways the apps write a season and episode code.
    enum Style {
        /// "S01E02", padded to two digits so codes line up across a row.
        case paddedTag
        /// "S1E2".
        case tag
        /// "S1 · E2".
        case caption
        /// "S1·E2", on play buttons.
        case dotted
        /// "S1:E2", in the player eyebrow.
        case colon
        /// "S1:E2", in Watch Party facts.
        case watchParty
        /// "S1 · E2", in Watch Party's episode lists.
        case watchPartyLine
        /// "S1 E2", on the tvOS Home marquee.
        case spaced
        /// "Season 1, Episode 2", read by a screen reader.
        case spoken
    }

    /// Whether a series names its episodes by air date.
    static func labelsByAirDate(_ labels: String?) -> Bool {
        labels == airDateLabels
    }

    /// The medium date ("Nov 20, 2026") that names an episode of a
    /// date-labeled series, as a calendar date with no time-zone shift; nil
    /// when the series uses numbers or the episode is undated.
    static func airDate(labels: String?, airDate: String?, locale: Locale = AppLanguage.formattingLocale) -> String? {
        guard labelsByAirDate(labels) else { return nil }
        return DetailDateFormatting.abbreviatedDate(airDate, locale: locale)
    }

    /// Whether the episode is named by its air date: a date-labeled series
    /// and a dated episode. A page that shows the air date elsewhere (a
    /// hero's facts line) then drops its season and episode line.
    static func isNamedByDate(labels: String?, airDate: String?) -> Bool {
        Self.airDate(labels: labels, airDate: airDate) != nil
    }

    /// How a list names an episode of a date-labeled series, whose air date
    /// sits on another line: its title (the matchup), or its date when
    /// untitled, or its code in `style` when undated too (a range when `end`
    /// is given; see `code`). Nil for a numbered series, which keeps its own
    /// "S01E02 · Title" form.
    static func datedSeriesName(
        title: String?,
        season: Int,
        episode: Int,
        end: Int? = nil,
        style: Style = .paddedTag,
        labels: String?,
        airDate: String?,
        locale: Locale = AppLanguage.formattingLocale
    ) -> String? {
        guard labelsByAirDate(labels) else { return nil }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return text(season: season, episode: episode, end: end, style: style, labels: labels, airDate: airDate, locale: locale)
    }

    /// The episode's label: its air date when the series is labeled by date
    /// and the episode is dated, else its code in `style` (a range when
    /// `end` is given; see `code`).
    static func text(
        season: Int,
        episode: Int,
        end: Int? = nil,
        style: Style = .paddedTag,
        labels: String?,
        airDate: String?,
        locale: Locale = AppLanguage.formattingLocale
    ) -> String {
        Self.airDate(labels: labels, airDate: airDate, locale: locale)
            ?? code(season: season, episode: episode, end: end, style: style, locale: locale)
    }

    /// The season and episode code in `style`, whatever the series' labels.
    ///
    /// `end` is the last episode a multi-episode video plays (E04-E05 gives
    /// 5; see `EpisodeRange`). The styles that name a range read
    /// "S01E04–E05" (`paddedTag`), "S1·E4–E5" (`dotted`, and `caption`,
    /// `colon`, `watchParty` and `watchPartyLine`, which have no range form
    /// of their own) and "Season 1, Episodes 4 to 5" (`spoken`); the others,
    /// and an `end` no later than `episode`, name the first episode alone.
    static func code(
        season: Int,
        episode: Int,
        end: Int? = nil,
        style: Style = .paddedTag,
        locale: Locale = AppLanguage.formattingLocale
    ) -> String {
        if let end, end > episode,
           let range = rangeCode(season: season, episode: episode, end: end, style: style, locale: locale) {
            return range
        }
        let s = LocaleFormat.codeNumber(season)
        let e = LocaleFormat.codeNumber(episode)
        let resource: LocalizedStringResource
        switch style {
        case .paddedTag: resource = .catalogEpisodeTag(padded(season), padded(episode))
        case .tag: resource = .catalogEpisodeTag(s, e)
        case .caption: resource = .catalogEpisodeCaption(s, e)
        case .dotted: resource = .detailEpisodeCode(s, e)
        case .colon: resource = .playerEyebrowEpisode(s, e)
        case .watchParty: resource = .watchPartyFactsEpisodeCode(s, e)
        case .watchPartyLine: resource = .watchPartyEpisodesLine(s, e)
        case .spaced: resource = .homeSeasonEpisode(s, e)
        case .spoken:
            return [seasonName(season, locale: locale), AppLanguage.string(.detailEpisode(LocaleFormat.integer(episode, locale: locale)), locale: locale)]
                .joined(separator: ", ")
        }
        return AppLanguage.string(resource, locale: locale)
    }

    /// The range code in `style`, or nil when `style` has no range form.
    private static func rangeCode(season: Int, episode: Int, end: Int, style: Style, locale: Locale) -> String? {
        let resource: LocalizedStringResource
        switch style {
        case .paddedTag:
            resource = .catalogEpisodeRangeTag(padded(season), padded(episode), padded(end))
        case .dotted, .caption, .colon, .watchParty, .watchPartyLine:
            // The catalog has no spaced "S1 · E4–E5" or "S1:E4–E5" form; the
            // caption, player and Watch Party styles borrow the dotted range code.
            resource = .detailEpisodeRangeCode(
                LocaleFormat.codeNumber(season), LocaleFormat.codeNumber(episode), LocaleFormat.codeNumber(end)
            )
        case .spoken:
            resource = .detailEpisodeRangeSpoken(
                LocaleFormat.integer(season, locale: locale),
                LocaleFormat.integer(episode, locale: locale),
                LocaleFormat.integer(end, locale: locale)
            )
        case .tag, .spaced:
            return nil
        }
        return AppLanguage.string(resource, locale: locale)
    }

    /// Two digits at least, in ASCII digits like every code (D78).
    private static func padded(_ number: Int) -> String {
        String(format: "%02d", number)
    }

    /// "Season 1", or "Specials" for season 0.
    private static func seasonName(_ season: Int, locale: Locale) -> String {
        AppLanguage.string(season == 0 ? .detailSpecials : .detailSeason(LocaleFormat.integer(season, locale: locale)), locale: locale)
    }
}
