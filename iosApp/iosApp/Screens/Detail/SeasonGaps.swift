import Foundation

// Missing and upcoming seasons in the Series page's season picker. Seasons
// the library has no file for come from
// `GET /api/v2/catalog/items/{series}/unavailable-seasons` and sit among the
// library's seasons by number. Selecting one shows its episodes as the
// episode rail's gap cards. The server's contract is in Silo-Server's
// docs/catalog-api.md, "Missing and upcoming seasons".

/// A season of the series that no library has a file for.
struct UnavailableSeason: Decodable, Hashable, Identifiable {
    enum State: String, FallbackDecodable {
        /// At least one episode aired before today.
        case missing
        /// Every dated episode airs today or later.
        case upcoming
        case unknown

        static var fallback: Self { .unknown }
    }

    let contentId: String
    let seasonNumber: Int
    let title: String?
    @ArtworkURL var posterUrl: String? = nil
    let posterThumbhash: String?
    let state: State
    /// `YYYY-MM-DD`, the first of its dated episodes.
    let firstAirDate: String?
    let airedEpisodeCount: Int

    var id: String { contentId }

    private enum CodingKeys: String, CodingKey {
        case contentId, seasonNumber, title, posterUrl, posterThumbhash, state, firstAirDate, airedEpisodeCount
    }

    init(
        contentId: String,
        seasonNumber: Int,
        title: String? = nil,
        posterUrl: String? = nil,
        posterThumbhash: String? = nil,
        state: State,
        firstAirDate: String? = nil,
        airedEpisodeCount: Int = 0
    ) {
        self.contentId = contentId
        self.seasonNumber = seasonNumber
        self.title = title
        self.posterUrl = posterUrl
        self.posterThumbhash = posterThumbhash
        self.state = state
        self.firstAirDate = firstAirDate
        self.airedEpisodeCount = airedEpisodeCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        contentId = try c.decode(String.self, forKey: .contentId)
        seasonNumber = try c.decode(Int.self, forKey: .seasonNumber)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        posterUrl = try c.decode(ArtworkURL.self, forKey: .posterUrl).wrappedValue
        posterThumbhash = try c.decodeIfPresent(String.self, forKey: .posterThumbhash)
        state = try c.decode(State.self, forKey: .state)
        firstAirDate = try c.decodeIfPresent(String.self, forKey: .firstAirDate)
        airedEpisodeCount = try c.decodeIfPresent(Int.self, forKey: .airedEpisodeCount) ?? 0
    }
}

/// Two or more consecutive missing seasons, shown as one picker entry until
/// the viewer unfolds it. Unfolded, its entry becomes a Fold entry in the
/// same slot (same id, so focus holds), and a second Fold entry (`endId`)
/// follows the run's last season.
struct UnavailableSeasonRun: Hashable {
    let seasons: [UnavailableSeason]

    static let idPrefix = "season-run:"
    static let endIdPrefix = "season-run-end:"

    var id: String { Self.idPrefix + seasons[0].contentId }
    var endId: String { Self.endIdPrefix + seasons[0].contentId }
    var first: Int { seasons[0].seasonNumber }
    var last: Int { seasons[seasons.count - 1].seasonNumber }
}

/// One entry of the season picker.
enum SeasonPickerEntry: Hashable, Identifiable {
    /// A season the library has.
    case season(Season)
    /// A missing or upcoming season.
    case unavailable(UnavailableSeason)
    /// A folded run of missing seasons.
    case run(UnavailableSeasonRun)
    /// A Fold entry of an unfolded run: in the run's slot, or after its
    /// last season (`atEnd`).
    case fold(UnavailableSeasonRun, atEnd: Bool)

    var id: String {
        switch self {
        case .season(let season): season.id
        case .unavailable(let season): season.id
        case .run(let run): run.id
        case .fold(let run, let atEnd): atEnd ? run.endId : run.id
        }
    }
}

/// Late seasons can push the selection offscreen. Count each season
/// once whether its run is open or closed, so a Fold action keeps
/// control of the viewport.
struct SeasonPickerScrollSelection: Equatable {
    let seasonId: String?
    let seasonIds: [String]

    init(seasonId: String?, entries: [SeasonPickerEntry]) {
        self.seasonId = seasonId
        seasonIds = entries.flatMap { entry -> [String] in
            switch entry {
            case .run(let run): run.seasons.map(\.id)
            case .fold: []
            case .season, .unavailable: [entry.id]
            }
        }
    }
}

extension EpisodeGapRules {
    /// The season picker's entries: the library's seasons and the ones it has
    /// none of, in season order (Specials first). Consecutive missing seasons
    /// (no library or upcoming season between them; numbering gaps alone do
    /// not break a run) of more than one become one folded run. Upcoming
    /// seasons never fold. An unavailable season the library now has,
    /// specials, one in an unknown state and a repeat of a season number
    /// (the first stays) are left out. Lists none while `seasons` is empty
    /// (not read yet, or its read failed). Mirrors the web client's
    /// `buildSeasonPickerEntries`.
    static func seasonPickerEntries(seasons: [Season], unavailable: [UnavailableSeason]) -> [SeasonPickerEntry] {
        guard !seasons.isEmpty else { return [] }
        var have = Set(seasons.map(\.seasonNumber))
        let library = seasons.sortedForDisplay()
        let extra = unavailable
            .filter { $0.seasonNumber > 0 && $0.state != .unknown && have.insert($0.seasonNumber).inserted }
            .sorted { $0.seasonNumber < $1.seasonNumber }

        var entries: [SeasonPickerEntry] = []
        var run: [UnavailableSeason] = []
        func flush() {
            if run.count > 1 {
                entries.append(.run(UnavailableSeasonRun(seasons: run)))
            } else if let only = run.first {
                entries.append(.unavailable(only))
            }
            run = []
        }
        func add(_ season: UnavailableSeason) {
            if season.state == .missing {
                run.append(season)
            } else {
                flush()
                entries.append(.unavailable(season))
            }
        }
        // Library seasons keep their display order (Specials first); each
        // unavailable season goes before the first library season numbered
        // above it.
        var next = extra[...]
        for season in library {
            let isSpecials = season.isSpecials == true || season.seasonNumber == 0
            while !isSpecials, let candidate = next.first, candidate.seasonNumber < season.seasonNumber {
                add(candidate)
                next = next.dropFirst()
            }
            flush()
            entries.append(.season(season))
        }
        next.forEach(add)
        flush()
        return entries
    }

    /// The id of the picker entry that shows the season `seasonId` as
    /// selected: its own, or its run's while the run is folded. Nil when no
    /// entry holds it. Matches Android TV's `holds` and Roku's `pillOf`.
    static func selectedEntryId(in entries: [SeasonPickerEntry], seasonId: String?) -> String? {
        guard let seasonId else { return nil }
        return entries.first { entry in
            switch entry {
            case .season(let season): season.id == seasonId
            case .unavailable(let season): season.contentId == seasonId
            case .run(let run): run.seasons.contains { $0.contentId == seasonId }
            case .fold: false
            }
        }?.id
    }

    /// The selected season is not one of the library's seasons, so the page
    /// has nothing to play: no Play, Watch Party, shuffle or Mark Season
    /// Watched. Decided from `library` alone, so it holds while the list of
    /// unavailable seasons is still being read or after that read failed.
    /// False while `library` is empty (not read yet, or its read failed), so
    /// a page's default season never counts as one.
    static func selectsUnavailableSeason(library: [Season], selected: Season?) -> Bool {
        guard let selected, !library.isEmpty else { return false }
        return !library.contains { $0.seasonNumber == selected.seasonNumber }
    }
}

extension Season {
    /// The season a picker entry for a fileless season selects. Its
    /// episode list is empty; the rail shows its episodes as gap cards.
    init(unavailable season: UnavailableSeason) {
        contentId = season.contentId
        seasonNumber = season.seasonNumber
        isSpecials = false
        title = season.title
        overview = nil
        airDate = season.firstAirDate
        episodeCount = 0
        posterThumbhash = season.posterThumbhash
        userData = nil
        posterUrl = season.posterUrl
    }
}

extension UnavailableSeason {
    /// "Season N", as the library's seasons are labelled, even when the
    /// catalog supplies a title.
    func name(locale: Locale) -> String {
        EpisodeLabel.seasonName(seasonNumber, locale: locale)
    }

    /// The premiere date an upcoming season's pill shows beside its name
    /// ("Jan 7, 2027"); nil for a missing season and one with no date.
    func pillDate(locale: Locale) -> String? {
        guard state == .upcoming else { return nil }
        return DetailDateFormatting.abbreviatedDate(firstAirDate, locale: locale)
    }

    /// "Season 2, missing. 15 episodes aired." or "Season 3, upcoming.
    /// Premieres Jan 7, 2027." The name and date are isolated in a
    /// right-to-left language, as text joined outside the catalog is.
    func accessibilityLabel(locale: Locale) -> String {
        let language = AppLanguage.language(of: locale)
        let name = AppLanguage.isolated(name(locale: locale), language: language)
        switch state {
        case .upcoming:
            let date = AppLanguage.isolated(pillDate(locale: locale) ?? "", language: language)
            return AppLanguage.string(.detailSeasonsUpcomingLabel(name, date), locale: locale)
        case .missing, .unknown:
            return AppLanguage.string(.detailSeasonsMissingLabel(name, airedEpisodeCount), locale: locale)
        }
    }
}

extension UnavailableSeasonRun {
    /// "Seasons 2–16".
    func title(locale: Locale) -> String {
        let (first, last) = numbers(locale: locale)
        return AppLanguage.string(.detailSeasonsMissingRun(first, last), locale: locale)
    }

    /// "Seasons 2 to 16 missing, 15 seasons. Show all."
    func accessibilityLabel(locale: Locale) -> String {
        let (first, last) = numbers(locale: locale)
        return AppLanguage.string(.detailSeasonsMissingRunLabel(first, last, seasons.count), locale: locale)
    }

    /// "Fold seasons 2 to 16".
    func foldAccessibilityLabel(locale: Locale) -> String {
        let (first, last) = numbers(locale: locale)
        return AppLanguage.string(.detailSeasonsFoldRunLabel(first, last), locale: locale)
    }

    /// The run's end season numbers as identifiers: no digit grouping, in
    /// the language's own digits.
    private func numbers(locale: Locale) -> (first: String, last: String) {
        (LocaleFormat.integer(first, locale: locale), LocaleFormat.integer(last, locale: locale))
    }
}

extension SeasonPickerEntry {
    /// What a missing, upcoming, run or Fold pill says, on every platform;
    /// nil for a library season, which each platform labels its own way.
    func gapPillText(locale: Locale) -> (title: String, date: String?, accessibilityLabel: String)? {
        switch self {
        case .season:
            nil
        case .unavailable(let season):
            (season.name(locale: locale), season.pillDate(locale: locale), season.accessibilityLabel(locale: locale))
        case .run(let run):
            (run.title(locale: locale), nil, run.accessibilityLabel(locale: locale))
        case .fold(let run, _):
            (AppLanguage.string(.detailMissingFold, locale: locale), nil, run.foldAccessibilityLabel(locale: locale))
        }
    }
}

/// Apple TV: a rail card where the continuous episode rail crosses from one
/// library season into the next over missing seasons, so the jump does not
/// go unseen. It stands for the season picker entry of those seasons (one
/// missing season, or their folded run) and says and does what its pill
/// does.
struct SeasonGapMarker: Hashable {
    /// A missing season's entry, or a folded run's.
    let entry: SeasonPickerEntry
    /// What the card can show greyed out behind its pill, in order: the
    /// first skipped season's poster, then the series poster, each URL
    /// once. The card steps to the next when one fails to load and shows
    /// the plain card after the last.
    var artCandidates: [EpisodeGapArt] = []

    /// What Select on a marker did: the pill that takes focus, and whether
    /// the page must select that pill's season.
    struct Opening: Equatable {
        let focusId: String
        let selectsSeason: Bool
    }

    static let idPrefix = "season-gap:"

    var id: String { Self.idPrefix + entry.id }
    /// The id of the season picker entry selecting the marker selects.
    var pillId: String { entry.id }
    var seasonNumber: Int {
        switch entry {
        case .unavailable(let season): season.seasonNumber
        case .run(let run), .fold(let run, _): run.first
        case .season(let season): season.seasonNumber
        }
    }

    /// "Seasons 2–37", or the season's name.
    func title(locale: Locale) -> String {
        entry.gapPillText(locale: locale)?.title ?? ""
    }

    func accessibilityLabel(locale: Locale) -> String {
        entry.gapPillText(locale: locale)?.accessibilityLabel ?? ""
    }

    /// The rail item standing for a marker `id`, in its first season's
    /// place.
    static func railItem(id: String, seasonNumber: Int) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id, seasonNumber: seasonNumber, episodeNumber: 0, title: nil, overview: nil,
            airDate: nil, runtime: nil, imdbId: nil, tmdbId: nil, tvdbId: nil,
            stillUrl: nil, stillThumbhash: nil, userData: nil, files: nil
        )
    }

    /// The missing card the marker is drawn as, showing `art`.
    func card(art: EpisodeGapArt) -> EpisodeGap {
        EpisodeGap(
            seasonId: pillId, episode: Self.railItem(id: id, seasonNumber: seasonNumber),
            kind: .missing, airDate: .distantPast, art: art
        )
    }
}

extension EpisodeGapsStore {
    /// The rail with a marker wherever it crosses from one library season
    /// into the next with missing seasons between them: one per picker
    /// entry of those seasons as the picker shows them folded, so a run
    /// the viewer unfolded still gets one marker. Nothing marks seasons
    /// before the first library season or after the last, or where the
    /// rail does not hold both neighbours; without the seasons list the
    /// rail stays as it is.
    func markingSkippedSeasons(
        _ merge: EpisodeGapMerge, library: [Season], seriesPoster: EpisodeGapImage = EpisodeGapImage()
    ) -> EpisodeGapMerge {
        let entries = EpisodeGapRules.seasonPickerEntries(seasons: library, unavailable: unavailableSeasons)
        func marker(_ entry: SeasonPickerEntry, first: UnavailableSeason) -> SeasonGapMarker {
            let poster = EpisodeGapImage(url: first.posterUrl, thumbhash: first.posterThumbhash)
            return SeasonGapMarker(entry: entry, artCandidates: EpisodeGapRules.artCandidates([poster, seriesPoster]))
        }
        let markers: [SeasonGapMarker] = entries.compactMap { entry in
            switch entry {
            case .run(let run): marker(entry, first: run.seasons[0])
            case .unavailable(let season) where season.state == .missing: marker(entry, first: season)
            default: nil
            }
        }
        guard !markers.isEmpty, !merge.items.isEmpty else { return merge }
        let libraryNumbers = Set(library.map(\.seasonNumber))
        var result = merge
        result.items = []
        result.items.reserveCapacity(merge.items.count + markers.count)
        var previous: Int?
        for item in merge.items {
            let season = item.seasonNumber
            if let low = previous, season > low, libraryNumbers.contains(low), libraryNumbers.contains(season) {
                for marker in markers where marker.seasonNumber > low && marker.seasonNumber < season {
                    result.seasonMarkers[marker.id] = marker
                    result.items.append(SeasonGapMarker.railItem(id: marker.id, seasonNumber: marker.seasonNumber))
                }
            }
            result.items.append(item)
            previous = season
        }
        return result
    }

    /// Select on a rail marker: what Select on its pill does, and focus
    /// moves up to that pill, as Android TV does. A run unfolds and its
    /// leading Fold pill (which keeps the run pill's id) takes focus; a run
    /// the viewer already unfolded stays open. A single missing season's
    /// own pill takes focus, and the page selects that season.
    func openSeasonMarker(_ marker: SeasonGapMarker) -> SeasonGapMarker.Opening {
        switch marker.entry {
        case .run(let run), .fold(let run, _):
            if !isSeasonRunUnfolded(run.id) { toggleSeasonRun(run.id) }
            return SeasonGapMarker.Opening(focusId: run.id, selectsSeason: false)
        case .unavailable, .season:
            return SeasonGapMarker.Opening(focusId: marker.pillId, selectsSeason: true)
        }
    }
}
