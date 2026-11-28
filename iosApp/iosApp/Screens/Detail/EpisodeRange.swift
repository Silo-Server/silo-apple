import Foundation

/// One episode a multi-episode video plays, in episode order: the row's own
/// first episode, then each folded (`spanned_episodes`) one.
struct EpisodePart: Hashable, Identifiable {
    let contentId: String
    let episodeNumber: Int
    let title: String?
    let overview: String?
    var id: String { contentId }
}

/// A season episode row whose video holds several consecutive episodes
/// (a multi-episode file such as `S01E04-E05`). The server lists it once, for
/// its first episode, and leaves the later episodes out of the season list;
/// `spannedEpisodes` names them. Matches the web and Android clients.
enum EpisodeRange {
    /// A trailing part number: "Name (2)", "Name, Part 2", "Name: Part 2",
    /// "Name - Part 2". Metadata providers title the halves of a two-parter
    /// this way.
    private static let partSuffix = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: #"^(.*?)(?:\s*\(\d+\)|[\s,:–-]+Part\s+\d+)\s*$"#,
        options: [.caseInsensitive]
    )

    /// The title a multi-episode row shows. Parts named "Name (1)",
    /// "Name (2)" (or "Name, Part 1") show their shared name once; numbered
    /// parts with other names drop their numbers and are joined with " / ",
    /// as are parts without numbers. Untitled parts are left out.
    static func combinedTitle(_ titles: [String?]) -> String {
        let titles = titles
            .map { $0?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
            .filter { !$0.isEmpty }
        guard titles.count > 1 else { return titles.first ?? "" }
        let bases = titles.map(base(of:))
        if bases.contains(where: { $0.isEmpty }) {
            return titles.joined(separator: " / ")
        }
        return bases.allSatisfy { $0 == bases[0] } ? bases[0] : bases.joined(separator: " / ")
    }

    /// The title without its part marker, or "" when it has none.
    private static func base(of title: String) -> String {
        let range = NSRange(title.startIndex..., in: title)
        guard let match = partSuffix.firstMatch(in: title, range: range),
              let group = Range(match.range(at: 1), in: title) else { return "" }
        return title[group].trimmingCharacters(in: .whitespacesAndNewlines)
    }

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
        [EpisodePart(contentId: contentId, episodeNumber: episodeNumber, title: title, overview: overview)]
            + (spannedEpisodes ?? []).map {
                EpisodePart(
                    contentId: $0.contentId, episodeNumber: $0.episodeNumber, title: $0.title, overview: $0.overview
                )
            }
    }

    /// The combined title of every episode the row plays; the row's own
    /// title for a single episode.
    var combinedTitle: String? {
        let combined = EpisodeRange.combinedTitle(parts.map(\.title))
        return combined.isEmpty ? title : combined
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

    /// "Episode 4, Aliens of London", read for the tab.
    func tabSpoken(locale: Locale = AppLanguage.formattingLocale) -> String {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return AppLanguage.string(
            .detailEpisodePartSpoken(LocaleFormat.integer(episodeNumber, locale: locale), title),
            locale: locale
        )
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
