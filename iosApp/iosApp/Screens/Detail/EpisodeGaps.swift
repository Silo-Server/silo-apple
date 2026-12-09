import Foundation
import Observation

// Upcoming and missing episode cards in the Series page's episode rail.
// Episodes the season lists without a file come from
// `GET /api/v2/catalog/items/{season}/unavailable-episodes` and sit among the
// real episodes by number: those airing today or later are upcoming, earlier
// ones are missing. A missing card can request its whole season through the
// existing requests system. The server's contract is in Silo-Server's
// docs/catalog-api.md, "Upcoming and missing episodes".

enum EpisodeGapKind: Hashable {
    case upcoming
    case missing

    /// "Upcoming" or "Missing"; cards show it in capitals.
    func tagText(locale: Locale) -> String {
        AppLanguage.string(self == .upcoming ? .detailUpcomingTag : .detailMissingTag, locale: locale)
    }
}

/// The art a gap card shows: the episode's own still, then the season
/// poster, then the series poster, then a blank card.
enum EpisodeGapArt: Hashable {
    case image(url: String, thumbhash: String?)
    case blank
}

/// A poster URL and its thumbhash.
struct EpisodeGapImage: Hashable {
    var url: String?
    var thumbhash: String?
}

struct EpisodeGap: Hashable {
    let episode: EpisodeListItem
    let kind: EpisodeGapKind
    /// Start of the air date's day in the device's calendar.
    let airDate: Date
    let art: EpisodeGapArt

    /// The air date in the app's medium date style.
    func dateText(locale: Locale) -> String {
        DetailDateFormatting.abbreviatedDate(episode.airDate, locale: locale) ?? ""
    }

    /// Whole days from the start of `today` to the air date.
    func daysUntilAir(today: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: today), to: airDate).day ?? 0
    }

    /// "Airs – Jan 17, 2027", "Airs today" or "Aired Oct 18, 2026".
    func pillText(locale: Locale, today: Date = Date()) -> String {
        switch kind {
        case .upcoming where daysUntilAir(today: today) <= 0:
            return AppLanguage.string(.detailUpcomingAirsToday, locale: locale)
        case .upcoming:
            return AppLanguage.string(.detailUpcomingAirs(dateText(locale: locale)), locale: locale)
        case .missing:
            return AppLanguage.string(.detailMissingAired(dateText(locale: locale)), locale: locale)
        }
    }

    /// "Tomorrow" or "In 39 days" for an upcoming episode; nil for one airing
    /// today and for a missing one.
    func relativeText(locale: Locale, today: Date = Date()) -> String? {
        guard kind == .upcoming else { return nil }
        let days = daysUntilAir(today: today)
        switch days {
        case ...0: return nil
        case 1: return AppLanguage.string(.detailUpcomingTomorrow, locale: locale)
        default: return AppLanguage.string(.detailUpcomingInDays(days), locale: locale)
        }
    }

    func accessibilityLabel(title: String, locale: Locale) -> String {
        let date = dateText(locale: locale)
        return AppLanguage.string(
            kind == .upcoming
                ? .detailUpcomingAccessibilityLabel(title, date)
                : .detailMissingAccessibilityLabel(title, date),
            locale: locale
        )
    }
}

/// What a missing card offers. Requests name seasons, so it asks for the
/// episode's whole season.
enum EpisodeGapRequestState: Equatable {
    case none
    case requestable
    case pending
    case requested
}

/// The Apple TV header's main button while a gap card has focus. A missing
/// season that can be neither requested nor shown as requested gets no
/// button, so a dead Request button never looks pressable.
enum EpisodeGapHeroButton: Equatable {
    case airs
    case request
    case requesting
    case requested

    init?(kind: EpisodeGapKind, requestState: EpisodeGapRequestState) {
        if kind == .upcoming {
            self = .airs
            return
        }
        switch requestState {
        case .none: return nil
        case .requestable: self = .request
        case .pending: self = .requesting
        case .requested: self = .requested
        }
    }

    var isEnabled: Bool { self == .request }
}

/// The pure rules behind gap cards, shared with the web client's
/// `upcomingEpisodes.ts`.
enum EpisodeGapRules {
    /// A run longer than this many missing episodes becomes one stack.
    static let missingStackThreshold = 3

    enum Group<T> {
        case single(T)
        case stack([T])
    }

    /// Splits a season's fileless episodes by the device's local date: those
    /// airing today or later are upcoming, earlier ones are missing. Episodes
    /// in `listed` (a file arrived since) and undated ones are left out.
    static func split(
        _ unavailable: [EpisodeListItem],
        listed: Set<String>,
        today: Date = Date(),
        calendar: Calendar = .current
    ) -> (upcoming: [(EpisodeListItem, Date)], missing: [(EpisodeListItem, Date)]) {
        let startOfToday = calendar.startOfDay(for: today)
        var upcoming: [(EpisodeListItem, Date)] = []
        var missing: [(EpisodeListItem, Date)] = []
        for episode in unavailable where !listed.contains(episode.contentId) {
            guard let airs = airDate(episode.airDate, calendar: calendar) else { continue }
            if airs >= startOfToday {
                upcoming.append((episode, airs))
            } else {
                missing.append((episode, airs))
            }
        }
        return (upcoming, missing)
    }

    /// A `YYYY-MM-DD` date as the start of that day in `calendar`'s time
    /// zone. The wire date is Gregorian whatever calendar the device uses.
    static func airDate(_ value: String?, calendar: Calendar = .current) -> Date? {
        guard let value, value.count >= 10 else { return nil }
        let parts = value.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// The episode's own still, then the season poster, then the series
    /// poster, then a blank card. A still the server filled in from series
    /// art (`still_is_episode_still` false) is not the episode's own.
    /// `hidesStills` is the profile's "hide images of unwatched episodes":
    /// a missing or upcoming episode is always unwatched.
    static func art(
        for episode: EpisodeListItem,
        seasonPoster: EpisodeGapImage,
        seriesPoster: EpisodeGapImage,
        hidesStills: Bool = false
    ) -> EpisodeGapArt {
        if !hidesStills, let still = episode.stillUrl, !still.isEmpty, episode.stillIsEpisodeStill != false {
            return .image(url: still, thumbhash: episode.stillThumbhash)
        }
        for poster in [seasonPoster, seriesPoster] {
            if let url = poster.url, !url.isEmpty {
                return .image(url: url, thumbhash: poster.thumbhash)
            }
        }
        return .blank
    }

    /// Groups missing episodes into the cards the season shows: a run of more
    /// than `missingStackThreshold` missing episodes with nothing shown
    /// between them (no episode with a file, no upcoming card) becomes one
    /// stack. `shownNumbers` are the episode numbers of every other card in
    /// the season; numbering gaps alone do not break a run.
    static func groupMissingRuns<T>(
        _ missing: [T],
        shownNumbers: [Int],
        number: (T) -> Int
    ) -> [Group<T>] {
        var runs: [[T]] = []
        for item in missing.sorted(by: { number($0) < number($1) }) {
            if let previous = runs.last?.last {
                let low = number(previous), high = number(item)
                if !shownNumbers.contains(where: { $0 > low && $0 < high }) {
                    runs[runs.count - 1].append(item)
                    continue
                }
            }
            runs.append([item])
        }
        return runs.flatMap { run -> [Group<T>] in
            run.count > missingStackThreshold ? [.stack(run)] : run.map { .single($0) }
        }
    }
}

/// A run of more than three missing episodes. Folded, its card is a stack;
/// unfolded, the same slot becomes a Fold card, and a second Fold card
/// (`endId`) follows the run's last episode. The ids stay the same across
/// fold and unfold, so focus and scroll position hold.
struct EpisodeGapStack: Hashable {
    let id: String
    let gaps: [EpisodeGap]

    static let idPrefix = "gap-run:"
    static let endIdPrefix = "gap-run-end:"

    init(gaps: [EpisodeGap]) {
        self.id = Self.idPrefix + gaps[0].episode.contentId
        self.gaps = gaps
    }

    var endId: String { Self.endIdPrefix + id }
    var first: EpisodeGap { gaps[0] }
    var last: EpisodeGap { gaps[gaps.count - 1] }
    var seasonNumber: Int { first.episode.seasonNumber }

    /// "100 missing episodes".
    func countText(locale: Locale) -> String {
        AppLanguage.string(.detailMissingStackCount(gaps.count), locale: locale)
    }

    /// "S60E101–E200".
    func rangeCode(locale: Locale) -> String {
        EpisodeLabel.code(
            season: seasonNumber,
            episode: first.episode.episodeNumber,
            end: last.episode.episodeNumber,
            locale: locale
        )
    }

    /// "Aired Jan 13, 2025 – May 30, 2025".
    func airedText(locale: Locale) -> String {
        AppLanguage.string(
            .detailMissingStackAired(first.dateText(locale: locale), last.dateText(locale: locale)),
            locale: locale
        )
    }

    /// The folded run's screen reader label: "100 missing episodes, S60E101–E200".
    func stackAccessibilityLabel(locale: Locale) -> String {
        "\(countText(locale: locale)), \(rangeCode(locale: locale))"
    }

    /// A Fold card's screen reader label: "Fold, 100 missing episodes".
    func foldAccessibilityLabel(locale: Locale) -> String {
        "\(AppLanguage.string(.detailMissingFold, locale: locale)), \(countText(locale: locale))"
    }
}

/// What a gap card id in the merged rail stands for.
enum EpisodeGapEntry {
    case gap(EpisodeGap)
    /// A folded run.
    case stack(EpisodeGapStack)
    /// A Fold card of an unfolded run: in the run's own slot before its
    /// first episode, or after its last.
    case fold(EpisodeGapStack)

    var isFold: Bool {
        if case .fold = self { return true }
        return false
    }

    /// The episode that names the card's season and request state.
    var leadingGap: EpisodeGap {
        switch self {
        case .gap(let gap): return gap
        case .stack(let stack), .fold(let stack): return stack.first
        }
    }
}

/// The server calls gap cards need. `live` talks to the signed-in server.
struct EpisodeGapsService {
    /// `GET /api/v2/capabilities/unavailable-episodes` reports `available`.
    /// Throws when there is no definite answer (cancelled, network, server
    /// error), so the next season asks again.
    var isAvailable: () async throws -> Bool
    var unavailableEpisodes: (_ seasonId: String) async throws -> [EpisodeListItem]
    var requestDetail: (_ tmdbId: Int) async throws -> RequestMediaDetail
    var createRequest: (CreateRequestInput) async throws -> MediaRequest

    static let live = EpisodeGapsService(
        isAvailable: {
            do {
                return try await SiloAPI.shared.unavailableEpisodesAvailable()
            } catch where isNotOffered(error) {
                return false
            }
        },
        unavailableEpisodes: { try await SiloAPI.shared.unavailableEpisodes(seasonId: $0) },
        requestDetail: { try await SiloAPI.shared.requestsDetail(mediaType: .series, tmdbId: $0) },
        createRequest: { try await SiloAPI.shared.createRequest($0) }
    )

    /// The server has no capability route: an older server answers 404.
    static func isNotOffered(_ error: Error) -> Bool {
        switch error {
        case APIv2Error.httpStatus(404), APIv2Error.serverUpdateRequired:
            return true
        case APIv2Error.problem(let problem):
            return problem.status == 404
        default:
            return false
        }
    }
}

/// One season's gap inputs.
struct EpisodeGapsSeason: Equatable {
    let contentId: String
    let poster: EpisodeGapImage
    let seriesPoster: EpisodeGapImage
    /// The series' TMDB id, which names it to the requests system.
    let seriesTmdbId: Int?
}

extension EpisodeGapsSeason {
    init(season: Season, series: ItemDetail) {
        self.init(
            contentId: season.contentId,
            poster: EpisodeGapImage(url: season.posterUrl, thumbhash: season.posterThumbhash),
            seriesPoster: EpisodeGapImage(url: series.posterUrl, thumbhash: series.posterThumbhash),
            seriesTmdbId: series.tmdbId.flatMap { Int($0) }
        )
    }
}

/// Upcoming and missing episodes for the seasons a Series page visits, and
/// the season requests their cards offer. One store per page.
@MainActor
@Observable
final class EpisodeGapsStore {
    private let service: EpisodeGapsService
    private let requests: RequestsFeatureStore

    /// Nil until the capability probe answers.
    private var isAvailable: Bool?
    /// Season content id → its fileless episodes and art.
    private var seasons: [String: (episodes: [EpisodeListItem], poster: EpisodeGapImage, seriesPoster: EpisodeGapImage)] = [:]
    private var requestDetail: RequestMediaDetail?
    private var requestDetailTmdbId: Int?
    private var pendingSeasons: Set<Int> = []
    private var requestedSeasons: Set<Int> = []
    /// Ids of the runs the viewer unfolded in `unfoldedSeasonId`.
    private var unfoldedRuns: Set<String> = []
    private var unfoldedSeasonId: String?
    /// The run the rail should move to after a fold from the run's end card,
    /// whose own slot goes away. The rail clears it once handled.
    private(set) var pendingFoldTarget: String?
    /// Why the last request failed, until it is dismissed or retried.
    private(set) var requestError: String?

    /// Cards found by the last `merged(_:)`, by id. Derived from the rail's
    /// own list, so they are a cache rather than observed state.
    @ObservationIgnored private var entries: [String: EpisodeGapEntry] = [:]

    init(service: EpisodeGapsService = .live, requests: RequestsFeatureStore? = nil) {
        self.service = service
        self.requests = requests ?? .shared
    }

    func entry(for contentId: String) -> EpisodeGapEntry? {
        entries[contentId]
    }

    func isGap(_ contentId: String?) -> Bool {
        contentId.map { entries[$0] != nil } ?? false
    }

    /// Unfolds a folded run, or folds an unfolded one. `cardId` is the card
    /// that asked: folding from the run's end card moves the rail back to
    /// the run's stack.
    func toggleRun(_ id: String, from cardId: String) {
        if unfoldedRuns.remove(id) != nil {
            if cardId != id { pendingFoldTarget = id }
        } else {
            unfoldedRuns.insert(id)
        }
    }

    func clearPendingFoldTarget() {
        pendingFoldTarget = nil
    }

    /// Loads `season`'s gaps once for the page's life, then the series'
    /// request detail when a missing card could offer a request. Unfold
    /// state resets when the season changes. Any failure leaves the season
    /// without gap cards; the real episodes are never affected.
    func load(_ season: EpisodeGapsSeason) async {
        if unfoldedSeasonId != season.contentId {
            unfoldedSeasonId = season.contentId
            unfoldedRuns = []
            pendingFoldTarget = nil
        }
        if isAvailable == nil {
            // Kept only once the server answered; anything else asks again.
            isAvailable = try? await service.isAvailable()
        }
        guard isAvailable == true else { return }
        if seasons[season.contentId] == nil {
            guard let episodes = try? await service.unavailableEpisodes(season.contentId) else { return }
            seasons[season.contentId] = (episodes, season.poster, season.seriesPoster)
        }
        await loadRequestDetail(tmdbId: season.seriesTmdbId)
    }

    /// The real episodes with every loaded gap placed by episode number in
    /// its season, long missing runs folded into one stack card (or, while
    /// unfolded, a Fold card, the run, and a second Fold card). A gap whose
    /// season has no real episode in the list is left out, and so is one the
    /// list already holds (a file arrived since).
    func merged(
        _ episodes: [EpisodeListItem],
        spoilers: EpisodeSpoilerSettings = .off,
        today: Date = Date()
    ) -> [EpisodeListItem] {
        guard !seasons.isEmpty, !episodes.isEmpty else {
            entries = [:]
            return episodes
        }
        let listed = Set(episodes.map(\.contentId))
        var realNumbers: [Int: [Int]] = [:]
        for episode in episodes {
            realNumbers[episode.seasonNumber, default: []].append(episode.episodeNumber)
            if let end = episode.episodeNumberEnd, end > episode.episodeNumber {
                realNumbers[episode.seasonNumber, default: []].append(end)
            }
        }

        var found: [String: EpisodeGapEntry] = [:]
        // Per season, the inserted items in order with the number they sort by.
        var inserts: [Int: [(number: Int, item: EpisodeListItem)]] = [:]
        for (seasonId, season) in seasons {
            let split = EpisodeGapRules.split(season.episodes, listed: listed, today: today)
            let gap = { (kind: EpisodeGapKind, pair: (EpisodeListItem, Date)) in
                EpisodeGap(
                    episode: pair.0, kind: kind, airDate: pair.1,
                    art: EpisodeGapRules.art(
                        for: pair.0, seasonPoster: season.poster, seriesPoster: season.seriesPoster,
                        hidesStills: spoilers.hidesImages
                    )
                )
            }
            let upcoming = split.upcoming.map { gap(.upcoming, $0) }
            let missing = split.missing.map { gap(.missing, $0) }
            guard let number = (upcoming.first ?? missing.first)?.episode.seasonNumber,
                  let shown = realNumbers[number] else { continue }

            var items: [(number: Int, item: EpisodeListItem)] = []
            for gap in upcoming {
                found[gap.episode.contentId] = .gap(gap)
                items.append((gap.episode.episodeNumber, gap.episode))
            }
            let groups = EpisodeGapRules.groupMissingRuns(
                missing,
                shownNumbers: shown + upcoming.map(\.episode.episodeNumber),
                number: \.episode.episodeNumber
            )
            for group in groups {
                switch group {
                case .single(let gap):
                    found[gap.episode.contentId] = .gap(gap)
                    items.append((gap.episode.episodeNumber, gap.episode))
                case .stack(let run):
                    let stack = EpisodeGapStack(gaps: run)
                    let first = stack.first.episode.episodeNumber
                    let isUnfolded = seasonId == unfoldedSeasonId && unfoldedRuns.contains(stack.id)
                    found[stack.id] = isUnfolded ? .fold(stack) : .stack(stack)
                    items.append((first, Self.placeholder(for: stack, id: stack.id)))
                    if isUnfolded {
                        for gap in run {
                            found[gap.episode.contentId] = .gap(gap)
                            items.append((first, gap.episode))
                        }
                        found[stack.endId] = .fold(stack)
                        items.append((first, Self.placeholder(for: stack, id: stack.endId)))
                    }
                }
            }
            // A run's items all carry its first episode's number; the stable
            // sort keeps Fold, the episodes, Fold in that order.
            inserts[number] = items.enumerated()
                .sorted { ($0.element.number, $0.offset) < ($1.element.number, $1.offset) }
                .map(\.element)
        }
        entries = found
        guard !inserts.isEmpty else { return episodes }

        var result: [EpisodeListItem] = []
        result.reserveCapacity(episodes.count + found.count)
        for (index, episode) in episodes.enumerated() {
            let season = episode.seasonNumber
            if var pending = inserts[season] {
                // At equal numbers the real episode comes first.
                while let next = pending.first, next.number < episode.episodeNumber {
                    result.append(next.item)
                    pending.removeFirst()
                }
                inserts[season] = pending
            }
            result.append(episode)
            let seasonEnds = index + 1 == episodes.count || episodes[index + 1].seasonNumber != season
            if seasonEnds, let rest = inserts[season] {
                result += rest.map(\.item)
                inserts[season] = []
            }
        }
        return result
    }

    /// A rail item standing for a run's card, in its first episode's place.
    private static func placeholder(for stack: EpisodeGapStack, id: String) -> EpisodeListItem {
        EpisodeListItem(
            contentId: id,
            seasonNumber: stack.seasonNumber,
            episodeNumber: stack.first.episode.episodeNumber,
            title: nil,
            overview: nil,
            airDate: stack.first.episode.airDate,
            runtime: nil,
            imdbId: nil,
            tmdbId: nil,
            tvdbId: nil,
            stillUrl: nil,
            stillThumbhash: nil,
            userData: nil,
            files: nil
        )
    }

    /// Whether a missing card offers its season: the same conditions under
    /// which the series' request page would offer it.
    func requestState(for gap: EpisodeGap) -> EpisodeGapRequestState {
        guard gap.kind == .missing,
              requests.missingSeasonsRequestable,
              let requestDetail else { return .none }
        let number = gap.episode.seasonNumber
        if pendingSeasons.contains(number) { return .pending }
        let season = requestDetail.seasons?.first { $0.seasonNumber == number }
        if requestedSeasons.contains(number) || season?.requested == true { return .requested }
        if requestDetail.request.requestable, season?.isRequestable == true { return .requestable }
        return .none
    }

    /// Requests the gap's whole season, then refreshes the request detail so
    /// every missing card of that season shows Requested.
    func request(_ gap: EpisodeGap) async {
        guard requestState(for: gap) == .requestable, let detail = requestDetail else { return }
        let number = gap.episode.seasonNumber
        pendingSeasons.insert(number)
        defer { pendingSeasons.remove(number) }
        requestError = nil
        do {
            let record = try await service.createRequest(CreateRequestInput(detail: detail, seasons: [number]))
            RequestsEventBus.shared.publish(record)
            requestedSeasons.insert(number)
        } catch {
            // As on the request page: say why, and leave the card
            // requestable so it can be tried again. A create that may have
            // reached the server is settled by the refresh below.
            requestError = RequestMutationFailure.isUncertain(error)
                ? RequestErrorCopy.unconfirmedSubmitMessage
                : RequestErrorCopy.message(for: error)
        }
        if let tmdb = requestDetailTmdbId, let refreshed = try? await service.requestDetail(tmdb) {
            requestDetail = refreshed
            if refreshed.seasons?.first(where: { $0.seasonNumber == number })?.requested == true {
                requestError = nil
            }
        }
    }

    func clearRequestError() {
        requestError = nil
    }

    private func loadRequestDetail(tmdbId: Int?) async {
        guard let tmdbId, tmdbId > 0,
              requestDetailTmdbId != tmdbId || requestDetail == nil,
              seasons.values.contains(where: { !$0.episodes.isEmpty }) else { return }
        // The requests probe may still be running when the page opens.
        if !requests.isResolved { await requests.refresh() }
        guard requests.missingSeasonsRequestable else { return }
        requestDetailTmdbId = tmdbId
        requestDetail = try? await service.requestDetail(tmdbId)
    }
}
