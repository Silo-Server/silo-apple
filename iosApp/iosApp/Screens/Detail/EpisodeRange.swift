import Foundation

/// One episode a multi-episode video plays, in episode order: the row's own
/// first episode, then each folded (`spanned_episodes`) one.
struct EpisodePart: Hashable, Identifiable {
    let contentId: String
    let episodeNumber: Int
    let title: String?
    let overview: String?
    /// The fields of this episode machine-translated by AI (`overview`).
    let machineTranslatedFields: [String]?
    var id: String { contentId }
}

/// A season episode row whose video holds several consecutive episodes
/// (a multi-episode file such as `S01E04-E05`). The server lists it once, for
/// its first episode, and leaves the later episodes out of the season list;
/// `spannedEpisodes` names them. Matches the web and Android clients.
enum EpisodeRange {
    /// Whether the parts' descriptions differ (trimmed), so the page offers a
    /// tab per episode. When they all share one description, or none has
    /// one, the page shows the first episode's description alone.
    static func partsDiffer(_ overviews: [String?]) -> Bool {
        let trimmed = overviews.map { $0?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        guard let first = trimmed.first else { return false }
        return trimmed.dropFirst().contains { $0 != first }
    }
}

extension EpisodeListItem {
    /// Whether this row's video holds several episodes (E04-E05).
    var isMultiEpisode: Bool { (episodeNumberEnd ?? episodeNumber) > episodeNumber }

    /// How many episodes the row plays: 1 for a single episode.
    var rangeCount: Int { 1 + (spannedEpisodes?.count ?? 0) }

    /// The row's own episode, then the folded ones, in order.
    var parts: [EpisodePart] {
        [EpisodePart(
            contentId: contentId, episodeNumber: episodeNumber, title: title, overview: overview,
            machineTranslatedFields: machineTranslatedFields
        )]
            + (spannedEpisodes ?? []).map {
                EpisodePart(
                    contentId: $0.contentId, episodeNumber: $0.episodeNumber, title: $0.title, overview: $0.overview,
                    machineTranslatedFields: $0.machineTranslatedFields
                )
            }
    }

    /// Whether the row's page offers a tab per episode.
    var showsPartTabs: Bool {
        EpisodeRange.partsDiffer(parts.map(\.overview))
    }

    /// The episode tabs of a multi-episode video whose episodes have
    /// different descriptions; nil shows the row's own description alone.
    var tabbedParts: [EpisodePart]? {
        showsPartTabs ? parts : nil
    }

    /// The tab chosen by `selectedId`, else the first one; nil without tabs.
    func tabbedPart(selectedId: String?) -> EpisodePart? {
        guard let parts = tabbedParts else { return nil }
        return parts.first { $0.contentId == selectedId } ?? parts.first
    }

    /// Whether `contentId` is one of the later episodes this row's video
    /// plays (not the row's own).
    func folds(_ contentId: String) -> Bool {
        spannedEpisodes?.contains { $0.contentId == contentId } ?? false
    }

    /// "2 episodes"; nil for a single episode.
    func rangeCountText(locale: Locale = AppLanguage.formattingLocale) -> String? {
        guard isMultiEpisode else { return nil }
        return AppLanguage.string(.detailEpisodeRangeCount(rangeCount), locale: locale)
    }
}

extension EpisodePart {
    /// "E4", the tab of this episode; a view renders it with `Text`.
    var tabCode: LocalizedStringResource {
        .detailEpisodePartCode(LocaleFormat.codeNumber(episodeNumber))
    }

    /// "Episode 4, Aliens of London", read for the tab; "Episode 4" when
    /// the episode is untitled.
    func tabSpoken(locale: Locale = AppLanguage.formattingLocale) -> String {
        let number = LocaleFormat.integer(episodeNumber, locale: locale)
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return AppLanguage.string(.detailEpisode(number), locale: locale)
        }
        return AppLanguage.string(.detailEpisodePartSpoken(number, title), locale: locale)
    }
}

extension Array where Element == EpisodeListItem {
    /// The row whose video plays `contentId` as a folded part, if any.
    func anchor(folding contentId: String) -> EpisodeListItem? {
        first { $0.folds(contentId) }
    }

    /// The row for `contentId`: its own, else the multi-episode video's row
    /// that plays it (E16 of E15–E16), since the season list has none for it.
    func row(for contentId: String) -> EpisodeListItem? {
        first { $0.contentId == contentId } ?? anchor(folding: contentId)
    }
}
