import Foundation
import Observation

// Upcoming and missing episode cards in the Series page's episode rail.
// Episodes the season lists without a file come from
// `GET /api/v2/catalog/items/{season}/unavailable-episodes` and sit among the
// real episodes by number: those airing today or later are upcoming, earlier
// ones are missing. A missing card can request its whole season through the
// existing requests system, as the season's request state
// (`GET /api/v2/catalog/items/{season}/request-state`) offers it. The
// server's contract is in Silo-Server's docs/catalog-api.md, "Upcoming and
// missing episodes".

enum EpisodeGapKind: Hashable {
    case upcoming
    case missing

    /// "Upcoming" or "Missing"; cards show it in capitals.
    var tag: LocalizedStringResource {
        self == .upcoming ? .detailUpcomingTag : .detailMissingTag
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
    /// The season item the episode was listed under.
    let seasonId: String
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
    /// Someone else requested the season: the viewer can follow the title's
    /// request to hear when it lands.
    case notifyMe
    /// The viewer follows someone else's request; tapping stops following.
    case notifying
    /// A follow or unfollow is sending, or the reads after it are under way.
    /// `following` is the state it started from, which the chip keeps showing.
    case notifyPending(following: Bool)

    /// "Requesting…" or "Requested", the chip's text on every platform once
    /// the season is no longer offered.
    var statusLabel: LocalizedStringResource? {
        switch self {
        case .pending: .detailMissingRequesting
        case .requested: .detailMissingRequested
        case .none, .requestable, .notifyMe, .notifying, .notifyPending: nil
        }
    }

    /// Whether a Notify me chip shows as following: nil for every other
    /// chip. A pending toggle keeps showing the state it started from.
    var showsFollowing: Bool? {
        switch self {
        case .notifyMe: false
        case .notifying: true
        case .notifyPending(let following): following
        case .none, .requestable, .pending, .requested: nil
        }
    }
}

/// A season's request state and the owner it was read for. Its offer is
/// sent for that owner only.
struct EpisodeGapSeasonRead {
    let answer: EpisodeGapSeasonRequest
    let owner: CapturedOrdinaryRequestAuth
}

/// A season's request state as the server reads it: what its missing
/// cards offer, and the createRequest body that requests exactly it.
struct EpisodeGapSeasonRequest: Decodable, Equatable {
    enum State: String, FallbackDecodable {
        case requestable
        case requested
        case none

        static var fallback: Self { .none }
    }

    let state: State
    let seasonNumber: Int
    /// Present only when `state` is requestable.
    let request: CreateRequestInput?
    /// Set when `state` is requested. Older servers leave them out.
    var requestedByViewer: Bool? = nil
    var following: Bool? = nil
    var tmdbId: Int? = nil

    /// The title to follow when someone else requested the season. An
    /// answer that does not say who requested it reads as the viewer's own.
    var followableTmdbId: Int? {
        state == .requested && requestedByViewer == false ? tmdbId : nil
    }
}

/// The Apple TV header's main button while a gap card has focus. A missing
/// season that can be neither requested nor shown as requested gets no
/// button, so a dead Request button never looks pressable.
enum EpisodeGapHeroButton: Equatable {
    case airs
    case request
    case requesting
    case requested
    case notifyMe
    case notifying
    case notifyPending(following: Bool)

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
        case .notifyMe: self = .notifyMe
        case .notifying: self = .notifying
        case .notifyPending(let following): self = .notifyPending(following: following)
        }
    }

    /// The button for a focused gap card. A Fold card offers none: like
    /// its chip in the rail, it only folds the run back.
    init?(entry: EpisodeGapEntry, requestState: EpisodeGapRequestState) {
        guard !entry.isFold else { return nil }
        self.init(kind: entry.leadingGap.kind, requestState: requestState)
    }

    var isEnabled: Bool { self == .request || self == .notifyMe || self == .notifying }

    /// Drawn enabled, so focus stays on it. A request or Notify me toggle
    /// that is sending keeps focus while it waits: disabled, tvOS would move
    /// focus on to the next button (Watchlist), and the next press, such as
    /// the one meant to undo the toggle, would land there.
    var keepsFocus: Bool {
        switch self {
        case .requesting, .notifyPending: true
        default: isEnabled
        }
    }

    /// Notify me, Notifying, or a toggle between them that is sending.
    var isNotify: Bool {
        switch self {
        case .notifyMe, .notifying, .notifyPending: true
        case .airs, .request, .requesting, .requested: false
        }
    }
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
    /// zone, or nil for anything else, a date that does not exist included.
    /// The wire date is Gregorian whatever calendar the device uses.
    static func airDate(_ value: String?, calendar: Calendar = .current) -> Date? {
        guard let value, value.count == 10,
              let day = DetailDateFormatting.calendarDate(value, in: calendar.timeZone)
        else { return nil }
        return calendar.startOfDay(for: day)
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
        return artCandidates([seasonPoster, seriesPoster]).first ?? .blank
    }

    /// The posters with a URL, in order, each URL once: what a card can
    /// fall back through when one fails to load.
    static func artCandidates(_ posters: [EpisodeGapImage]) -> [EpisodeGapArt] {
        var seen = Set<String>()
        return posters.compactMap { poster in
            guard let url = poster.url, !url.isEmpty, seen.insert(url).inserted else { return nil }
            return .image(url: url, thumbhash: poster.thumbhash)
        }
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
}

/// What a gap card id in the merged rail stands for.
enum EpisodeGapEntry: Hashable {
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

/// A season list with its gap cards placed: the rail's items, and what
/// each gap card id among them stands for.
struct EpisodeGapMerge {
    var items: [EpisodeListItem]
    var entries: [String: EpisodeGapEntry]
    /// Apple TV: the markers among `items` for missing seasons the rail
    /// skips, by id (see `EpisodeGapsStore.markingSkippedSeasons`).
    var seasonMarkers: [String: SeasonGapMarker] = [:]

    static func plain(_ episodes: [EpisodeListItem]) -> EpisodeGapMerge {
        EpisodeGapMerge(items: episodes, entries: [:])
    }
}

/// What the server offers of upcoming and missing episodes and seasons.
struct UnavailableEpisodesSupport: Equatable {
    /// It lists a season's fileless episodes and answers season request states.
    var episodes: Bool
    /// It also lists a series' fileless seasons.
    var seasons: Bool

    static let unavailable = Self(episodes: false, seasons: false)
    static let episodesOnly = Self(episodes: true, seasons: false)
    static let all = Self(episodes: true, seasons: true)
}

/// The server calls gap cards need. `live` talks to the signed-in server.
struct EpisodeGapsService {
    /// What `GET /api/v2/capabilities/unavailable-episodes` reports. Throws
    /// when there is no definite answer (cancelled, network, server error),
    /// so the next season asks again.
    var support: () async throws -> UnavailableEpisodesSupport
    /// Both season reads take the library the page shows the series in.
    var unavailableEpisodes: (_ seasonId: String, _ libraryId: Int?) async throws -> [EpisodeListItem]
    var requestState: (_ seasonId: String, _ libraryId: Int?) async throws -> EpisodeGapSeasonRead
    /// Sends the request for the owner of the read that offered it.
    var createRequest: (CreateRequestInput, CapturedOrdinaryRequestAuth) async throws -> MediaRequest
    var isCurrentOwner: (CapturedOrdinaryRequestAuth) async -> Bool
    /// Follows (`PUT`) or stops following (`DELETE`) the series' request,
    /// `/api/v2/requests/follows/series/{tmdb_id}`, for the owner of the
    /// read that offered it only. A follow answers the title's request
    /// state; an unfollow answers nothing.
    var setFollowing: (
        _ tmdbId: Int, _ following: Bool, _ owner: CapturedOrdinaryRequestAuth
    ) async throws -> RequestState? = { _, _, _ in nil }
    /// The series' request state as the request screens know it, to tell
    /// them about a follow that answered none: the app's last read of it.
    /// Nil when the app has none; a request screen opened later reads it
    /// fresh, so the series' full request detail (a TMDB read with
    /// watchlist side effects) is never read for it.
    var titleState: (_ tmdbId: Int, _ owner: CapturedOrdinaryRequestAuth) async -> RequestState? = { _, _ in nil }
    /// The series' fileless seasons as of `today` (`YYYY-MM-DD`), in the
    /// library the page shows the series in.
    var unavailableSeasons: (_ seriesId: String, _ libraryId: Int?, _ today: String) async throws -> [UnavailableSeason]
        = { _, _, _ in [] }

    static let live = EpisodeGapsService(
        support: {
            do {
                return try await SiloAPI.shared.unavailableEpisodesSupport()
            } catch where isNotOffered(error) {
                return .unavailable
            }
        },
        unavailableEpisodes: { try await SiloAPI.shared.unavailableEpisodes(seasonId: $0, libraryId: $1) },
        requestState: { try await SiloAPI.shared.seasonRequestState(seasonId: $0, libraryId: $1) },
        createRequest: { try await SiloAPI.shared.createRequest($0, owner: $1) },
        isCurrentOwner: { await SiloAPI.shared.isCurrentOwner($0) },
        setFollowing: { tmdbId, following, owner in
            if following {
                return try await SiloAPI.shared.followRequestMedia(mediaType: .series, tmdbId: tmdbId, owner: owner)
            }
            try await SiloAPI.shared.unfollowRequestMedia(mediaType: .series, tmdbId: tmdbId, owner: owner)
            return nil
        },
        titleState: { tmdbId, owner in
            // The cache holds the current profile's titles only.
            guard await SiloAPI.shared.isCurrentOwner(owner) else { return nil }
            return await RequestDetailCache.shared.requestState(mediaType: .series, tmdbId: tmdbId)
        },
        unavailableSeasons: { try await SiloAPI.shared.unavailableSeasons(seriesId: $0, libraryId: $1, today: $2) }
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
    /// The series' TMDB id: request events for other titles are ignored.
    let seriesTmdbId: Int?
    /// The library the page shows the series in, as its episodes are read.
    var libraryId: Int? = nil
}

extension EpisodeGapsSeason {
    init(season: Season, series: ItemDetail, libraryId: Int?) {
        self.init(
            contentId: season.contentId,
            poster: EpisodeGapImage(url: season.posterUrl, thumbhash: season.posterThumbhash),
            seriesPoster: EpisodeGapImage(url: series.posterUrl, thumbhash: series.posterThumbhash),
            seriesTmdbId: Self.tmdbId(series.tmdbId),
            libraryId: libraryId
        )
    }

    /// A catalog TMDB id as request records carry it: its leading digits,
    /// when they stand alone or before a "-" slug ("4242-synthetic"), as the
    /// server's NormalizeTMDBID reads it.
    static func tmdbId(_ value: String?) -> Int? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespaces) else { return nil }
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count == trimmed.count || trimmed.dropFirst(digits.count).first == "-"
        else { return nil }
        return Int(digits)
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
    private var support: UnavailableEpisodesSupport?
    /// The capability probe under way, shared by every caller until it ends.
    private var supportProbe: Task<UnavailableEpisodesSupport?, Never>?
    /// The series' seasons no library has a file for: empty until read,
    /// without the server's support, and after a failed read.
    private(set) var unavailableSeasons: [UnavailableSeason] = []
    /// Seasons whose gap read failed; nothing of theirs is kept.
    private var failedSeasons: Set<String> = []
    /// Each season's gap read under way, by season and library. Every
    /// load of it waits for that read, which alone publishes the answer;
    /// a caller leaving does not cancel it.
    private var gapReads: [String: Task<Void, Never>] = [:]
    /// The artwork the latest load of a season passed while its gap read
    /// was under way: the read is shared, its cards take this artwork.
    @ObservationIgnored private var pendingArt: [String: (poster: EpisodeGapImage, seriesPoster: EpisodeGapImage)] = [:]
    /// The series whose unavailable seasons were read on this page.
    private var unavailableSeasonsSeries: String?
    /// The page's read of that series' unavailable seasons while it is
    /// under way. Every caller for the series waits for it; a caller
    /// leaving does not cancel it.
    private var unavailableSeasonsRead: Task<Void, Never>?
    /// This page's read of the unavailable seasons has answered, with the
    /// list or a failure (none then). Until it has, a selected season it
    /// does not hold yet may still be on it.
    private(set) var unavailableSeasonsSettled = false
    /// Ids of the runs of missing seasons the viewer unfolded in the picker.
    private var unfoldedSeasonRuns: Set<String> = []
    /// Season content id → its fileless episodes and art.
    private var seasons: [String: (
        episodes: [EpisodeListItem], poster: EpisodeGapImage, seriesPoster: EpisodeGapImage, libraryId: Int?
    )] = [:]
    /// Season content id → its request state and who it was read for, once
    /// a read answered.
    private var seasonRequests: [String: EpisodeGapSeasonRead] = [:]
    /// Moves on when a request starts, when it ends, and when a request
    /// changes elsewhere: a read begun before is not applied, since the
    /// server may have answered it from the state before.
    private var readGeneration = 0
    /// Seasons whose answer predates the latest request: shown, but their
    /// offer waits until a read of their own answers again.
    private var staleSeasons: Set<String> = []
    /// The read of each season under way, shared by whoever asks for it in
    /// the same generation.
    private var seasonReads: [String: (generation: Int, task: Task<Void, Never>)] = [:]
    /// The generation whose read last answered each season.
    private var answeredGenerations: [String: Int] = [:]
    private var seriesTmdbId: Int?
    /// A request for the title is sending, or has ended and no read since
    /// has answered. Every Request chip of the title waits: the server
    /// allows one active request per title, and a create is never sent twice.
    private var isSending = false
    private var isUnconfirmed = false
    /// The profile changed under an unconfirmed request, so no read on this
    /// page can settle it.
    private var isUnconfirmedForGood = false
    /// Seasons whose request the server refused. The request state reads
    /// no TMDB data, so it can offer a season TMDB does not list, which
    /// createRequest refuses; it is not offered again on this page.
    private var refusedSeasons: Set<String> = []
    /// The request this page last sent, as it published it. Its echo from
    /// the requests event bus needs no read: the page reads after sending.
    private var publishedRequest: MediaRequest?
    /// A follow or unfollow of the title is sending, or the reads after it
    /// are under way: every Notify me / Notifying chip waits.
    private var isFollowSending = false
    /// A request change was heard while a follow sent: its reload waits
    /// until the follow settles.
    private var isReloadHeldForFollow = false
    /// The follow this page last told the request screens about. Heard
    /// back from the requests event bus, it needs nothing.
    private var publishedTitleState: RequestTitleStateUpdate?
    /// Ids of the runs the viewer unfolded, in any loaded season: on Apple
    /// TV's continuous rail, a neighbouring season's run stays on screen.
    private var unfoldedRuns: Set<String> = []
    /// The run the rail should move to after a fold from the run's end card,
    /// whose own slot goes away. The rail clears it once handled.
    private(set) var pendingFoldTarget: String?
    /// Why the last request failed, until it is dismissed or retried.
    private(set) var requestError: String?
    /// The content ids of the real episodes the page last listed, per
    /// season number: a fileless episode among them got a file and has no
    /// card. A season the page no longer lists keeps what it listed last.
    @ObservationIgnored private var listedEpisodes: [Int: Set<String>] = [:]

    init(service: EpisodeGapsService = .live, requests: RequestsFeatureStore? = nil) {
        self.service = service
        self.requests = requests ?? .shared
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

    /// Folds a run if it is unfolded; folding it again changes nothing.
    func foldRun(_ id: String) {
        unfoldedRuns.remove(id)
    }

    func clearPendingFoldTarget() {
        pendingFoldTarget = nil
    }

    /// The real episodes the page lists now, as it passes them to `merged`.
    /// A season whose missing episodes all got files since is not read,
    /// even after the page moved on to another season. Only seasons this
    /// page loaded gaps for, or lists now, are kept.
    func listEpisodes(_ episodes: [EpisodeListItem]) {
        let listed = Dictionary(grouping: episodes, by: \.seasonNumber).mapValues { Set($0.map(\.contentId)) }
        let loaded = Set(seasons.values.compactMap { $0.episodes.first?.seasonNumber })
        listedEpisodes = listedEpisodes
            .filter { loaded.contains($0.key) }
            .merging(listed) { $1 }
    }

    /// Folds every run again: the viewer picked another season (on iPhone,
    /// iPad and Mac, any season change), or the page's seasons changed.
    func resetUnfoldedRuns() {
        unfoldedRuns = []
        pendingFoldTarget = nil
    }

    /// Loads `season`'s gaps once for the page's life (their art follows
    /// each call's posters), then its request
    /// state when a missing card could offer a request. Any failure leaves
    /// the season without gap cards; the real episodes are never affected.
    func load(_ season: EpisodeGapsSeason) async {
        seriesTmdbId = season.seriesTmdbId
        if let loaded = seasons[season.contentId] {
            // The list stays; the art follows what the page passes now (a
            // season poster can arrive with a later read of the seasons).
            if loaded.poster != season.poster || loaded.seriesPoster != season.seriesPoster {
                seasons[season.contentId] = (loaded.episodes, season.poster, season.seriesPoster, loaded.libraryId)
            }
        } else {
            pendingArt[season.contentId] = (season.poster, season.seriesPoster)
            await readGaps(season)
        }
        // A caller that left keeps the shared read's answer but asks no more.
        guard !Task.isCancelled, support?.episodes == true, seasons[season.contentId] != nil else { return }
        await retryRequestState(for: season.contentId)
    }

    /// Reads `season`'s gaps, or waits for the read of it under way: a
    /// Retry and a return to the season before it answers ask the server
    /// once, and the season shows that one answer.
    private func readGaps(_ season: EpisodeGapsSeason) async {
        let key = "\(season.contentId) \(season.libraryId.map(String.init) ?? "-")"
        if let read = gapReads[key] {
            await read.value
            return
        }
        failedSeasons.remove(season.contentId)
        let read = Task { [service] in
            var episodes: [EpisodeListItem]?
            if await probeSupport()?.episodes == true {
                // Any failure leaves the season without gap cards.
                episodes = try? await service.unavailableEpisodes(season.contentId, season.libraryId)
            }
            gapReads[key] = nil
            let art = pendingArt.removeValue(forKey: season.contentId) ?? (season.poster, season.seriesPoster)
            if let episodes {
                if seasons[season.contentId] == nil {
                    seasons[season.contentId] = (episodes, art.poster, art.seriesPoster, season.libraryId)
                }
            } else {
                failedSeasons.insert(season.contentId)
            }
        }
        gapReads[key] = read
        await read.value
    }

    /// Where a season's gap read stands: a missing or upcoming season's
    /// rail has nothing else to show, so it loads until the read answers
    /// and says so when it failed.
    enum GapRead: Equatable {
        case loading
        case loaded
        /// Nothing was kept; loading the season again reads it again.
        case failed
    }

    func gapRead(_ seasonId: String) -> GapRead {
        if seasons[seasonId] != nil { return .loaded }
        return failedSeasons.contains(seasonId) ? .failed : .loading
    }

    /// Where the selected season's gap read stands when the library has
    /// none of it; nil for a library season, whose rail is its episodes.
    func filelessGapRead(library: [Season], selected: Season?) -> GapRead? {
        guard EpisodeGapRules.selectsUnavailableSeason(library: library, selected: selected),
              let selected else { return nil }
        return gapRead(selected.contentId)
    }

    /// The season the selection returns to when it is stranded: a season
    /// the library does not have (it left the library, or the settled list
    /// of unavailable seasons does not hold it, even inside a folded run)
    /// would show no rail and no picker entry. It returns to the season the
    /// page opened on (`opening`), else the library's default season. Nil
    /// while the list is still being read, before the library's seasons
    /// are, and for any selection one of them holds.
    func strandedSelectionFallback(library: [Season], selected: Season?, opening: Int?) -> Season? {
        guard unavailableSeasonsSettled,
              EpisodeGapRules.selectsUnavailableSeason(library: library, selected: selected),
              let selected else { return nil }
        let entries = EpisodeGapRules.seasonPickerEntries(seasons: library, unavailable: unavailableSeasons)
        guard EpisodeGapRules.selectedEntryId(in: entries, seasonId: selected.id) == nil else { return nil }
        return library.first { $0.seasonNumber == opening } ?? library.preferredResumeSeason()
    }

    /// Asks the server what it offers, once it has answered: anything other
    /// than an answer asks again next time. Callers that ask while a probe
    /// is under way wait for that probe; a caller leaving does not cancel it.
    private func probeSupport() async -> UnavailableEpisodesSupport? {
        if let support { return support }
        let probe = supportProbe ?? Task { [service] in try? await service.support() }
        supportProbe = probe
        let answer = await probe.value
        if supportProbe == probe { supportProbe = nil }
        if support == nil { support = answer }
        return support
    }

    /// Reads the series' missing and upcoming seasons for the season picker,
    /// as of the device's local date, once per page: back from another
    /// page, it asks nothing again, and a view that comes back while the
    /// read is under way waits for that read. A server without the list,
    /// or a failed read, leaves the picker with the library's seasons.
    func loadUnavailableSeasons(seriesId: String, libraryId: Int?, today: Date = Date()) async {
        guard unavailableSeasonsSeries != seriesId else {
            await unavailableSeasonsRead?.value
            return
        }
        // Nothing of another title's list carries over.
        unavailableSeasonsRead?.cancel()
        unavailableSeasons = []
        unavailableSeasonsSettled = false
        unfoldedSeasonRuns = []
        unavailableSeasonsSeries = seriesId
        let read = Task { [service] in
            var seasons: [UnavailableSeason] = []
            if await probeSupport()?.seasons == true {
                seasons = (try? await service.unavailableSeasons(seriesId, libraryId, Self.calendarDate(today))) ?? []
            }
            // Another series replaced this read (and cancelled it).
            guard !Task.isCancelled, unavailableSeasonsSeries == seriesId else { return }
            unavailableSeasons = seasons
            unavailableSeasonsSettled = true
            unavailableSeasonsRead = nil
        }
        unavailableSeasonsRead = read
        await read.value
    }

    /// `today` as the wire's `YYYY-MM-DD` in the device's time zone. The
    /// wire date is Gregorian whatever calendar the device uses.
    static func calendarDate(_ date: Date, calendar: Calendar = .current) -> String {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let day = gregorian.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    /// The season picker's entries: the library's seasons with the missing
    /// and upcoming ones among them, each run of missing seasons folded
    /// unless the viewer unfolded it.
    func seasonPicker(_ seasons: [Season]) -> [SeasonPickerEntry] {
        EpisodeGapRules.seasonPickerEntries(seasons: seasons, unavailable: unavailableSeasons).flatMap { entry in
            guard case .run(let run) = entry, unfoldedSeasonRuns.contains(run.id) else { return [entry] }
            return [.fold(run, atEnd: false)] + run.seasons.map { .unavailable($0) } + [.fold(run, atEnd: true)]
        }
    }

    /// The viewer unfolded the run of missing seasons `id`.
    func isSeasonRunUnfolded(_ id: String) -> Bool {
        unfoldedSeasonRuns.contains(id)
    }

    /// Unfolds a folded run of missing seasons, or folds an unfolded one.
    /// `id` is the run's id or the id of either of its Fold entries. Runs
    /// stay as the viewer left them while seasons are picked, even one
    /// inside the run; the page's store starts again for another title.
    func toggleSeasonRun(_ id: String) {
        let runId = id.hasPrefix(UnavailableSeasonRun.endIdPrefix)
            ? UnavailableSeasonRun.idPrefix + id.dropFirst(UnavailableSeasonRun.endIdPrefix.count)
            : id
        if unfoldedSeasonRuns.remove(runId) == nil { unfoldedSeasonRuns.insert(runId) }
    }

    /// Reads `seasonId`'s request state when the viewer comes to it and no
    /// read has answered for it yet, a request outdated its answer, or the
    /// title is still held. A read already under way is shared.
    func retryRequestState(for seasonId: String) async {
        guard !isSending, !isUnconfirmedForGood, seasons[seasonId] != nil,
              seasonRequests[seasonId] == nil || staleSeasons.contains(seasonId) || isUnconfirmed
        else { return }
        await readRequestStates(only: seasonId)
    }

    /// The real episodes with every loaded gap placed by episode number in
    /// its season, long missing runs folded into one stack card (or, while
    /// unfolded, a Fold card, the run, and a second Fold card). A gap whose
    /// season has no real episode in the list is left out, unless its season
    /// is `selectedSeasonId` and the library has none of it (a missing or
    /// upcoming season picked in the season picker): its cards then follow
    /// the list. A gap the list already holds (a file arrived since) is left
    /// out. Reads the store only, so a view body can call it.
    func merged(
        _ episodes: [EpisodeListItem],
        spoilers: EpisodeSpoilerSettings = .off,
        today: Date = Date(),
        selectedSeasonId: String? = nil
    ) -> EpisodeGapMerge {
        let filelessId = unavailableSeasons.contains { $0.contentId == selectedSeasonId } ? selectedSeasonId : nil
        guard !seasons.isEmpty, !episodes.isEmpty || filelessId != nil else { return .plain(episodes) }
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
                    seasonId: seasonId, episode: pair.0, kind: kind, airDate: pair.1,
                    art: EpisodeGapRules.art(
                        for: pair.0, seasonPoster: season.poster, seriesPoster: season.seriesPoster,
                        hidesStills: spoilers.hidesImages
                    )
                )
            }
            let upcoming = split.upcoming.map { gap(.upcoming, $0) }
            let missing = split.missing.map { gap(.missing, $0) }
            guard let number = (upcoming.first ?? missing.first)?.episode.seasonNumber,
                  let shown = realNumbers[number] ?? (seasonId == filelessId ? [] : nil) else { continue }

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
                    let isUnfolded = unfoldedRuns.contains(stack.id)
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
        guard !inserts.isEmpty else { return .plain(episodes) }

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
        // A fileless season's cards have no real episode to sit among.
        for number in inserts.keys.sorted() {
            result += inserts[number, default: []].map(\.item)
        }
        return EpisodeGapMerge(items: result, entries: found)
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

    /// What a missing card offers for its season, as the season's request
    /// state last read. While a request for the title is sending or
    /// unconfirmed, every requestable season waits; otherwise a season whose
    /// answer a request outdated shows nothing until its read answers.
    func requestState(for gap: EpisodeGap) -> EpisodeGapRequestState {
        guard gap.kind == .missing,
              requests.missingSeasonsRequestable,
              let answer = seasonRequests[gap.seasonId]?.answer else { return .none }
        switch answer.state {
        case .requested:
            // A request changed elsewhere may have withdrawn it; this page's
            // own request, sending or unconfirmed, cannot. Nobody here is
            // requesting, so it shows nothing until its read answers again.
            if staleSeasons.contains(gap.seasonId) && !isSending && !isUnconfirmed { return .none }
            guard answer.followableTmdbId != nil else { return .requested }
            let following = answer.following == true
            if isFollowSending { return .notifyPending(following: following) }
            return following ? .notifying : .notifyMe
        case .requestable where answer.request != nil && !refusedSeasons.contains(gap.seasonId):
            if isSending || isUnconfirmed { return .pending }
            // Its offer may predate a request; nobody here is requesting,
            // so it shows nothing until its read answers again.
            return staleSeasons.contains(gap.seasonId) ? .none : .requestable
        case .requestable, .none:
            return .none
        }
    }

    /// Posts the body the gap's season offered, then reads the loaded
    /// seasons again. Whatever the outcome, the title stays held until one
    /// of those reads answers, and each season's offer until its own read
    /// does. After a profile change no read can answer, so it stays held.
    func request(_ gap: EpisodeGap) async {
        guard requestState(for: gap) == .requestable,
              let offer = seasonRequests[gap.seasonId],
              let body = offer.answer.request else { return }
        isSending = true
        requestError = nil
        outdateSeasonAnswers()
        var readsAgain = true
        do {
            let record = try await service.createRequest(body, offer.owner)
            if await service.isCurrentOwner(offer.owner) {
                publishedRequest = record
                RequestsEventBus.shared.publish(record)
            } else {
                // Another profile acts now: this page's reads would answer
                // for it, so none can settle the request.
                isUnconfirmedForGood = true
                readsAgain = false
            }
        } catch where RequestMutationFailure.isUncertain(error) {
            requestError = RequestErrorCopy.unconfirmedSubmitMessage
            if RequestMutationFailure.isOwnerChanged(error) {
                isUnconfirmedForGood = true
                readsAgain = false
            }
        } catch {
            // As on the request page: say why. The read below decides
            // whether to offer the season again, unless the server refused
            // the season itself.
            requestError = RequestErrorCopy.message(for: error)
            if Self.isRefusal(error) { refusedSeasons.insert(gap.seasonId) }
        }
        // Reads begun while it was sending may predate it too.
        outdateSeasonAnswers()
        isUnconfirmed = true
        isSending = false
        if readsAgain {
            await readRequestStates(first: gap.seasonId)
        }
        if seasonRequests[gap.seasonId]?.answer.state == .requested {
            requestError = nil
        }
    }

    /// Follows the title's request from a Notify me chip, or stops
    /// following it from a Notifying one, for the profile whose read
    /// offered it, then reads every loaded season again: a follow covers
    /// the title's request, not one season.
    func toggleFollow(_ gap: EpisodeGap) async {
        let state = requestState(for: gap)
        guard state == .notifyMe || state == .notifying,
              let read = seasonRequests[gap.seasonId],
              let tmdbId = read.answer.followableTmdbId else { return }
        let follow = state == .notifyMe
        isFollowSending = true
        await sendFollow(follow, tmdbId: tmdbId, from: gap, read: read)
        isFollowSending = false
        // A request change heard meanwhile may postdate the follow's own
        // reads, or the follow read nothing: read every season again now.
        guard isReloadHeldForFollow else { return }
        isReloadHeldForFollow = false
        guard await service.isCurrentOwner(read.owner) else { return }
        await reloadRequestStates()
    }

    private func sendFollow(
        _ follow: Bool, tmdbId: Int, from gap: EpisodeGap, read: EpisodeGapSeasonRead
    ) async {
        requestError = nil
        let answered: RequestState?
        do {
            answered = try await service.setFollowing(tmdbId, follow, read.owner)
        } catch {
            let message = RequestErrorCopy.message(for: error)
            // As on the request page: a toggle that may have landed, or one
            // the server answered with a problem (the request may have
            // changed meanwhile), is settled by reading again. A read for
            // another profile says nothing about it.
            guard await service.isCurrentOwner(read.owner) else {
                requestError = message
                return
            }
            guard RequestMutationFailure.isUncertain(error),
                  !RequestMutationFailure.isOwnerChanged(error) else {
                requestError = message
                if case APIv2Error.problem = error {
                    readGeneration += 1
                    await readRequestStates()
                }
                return
            }
            // A toggle that may have landed shows no failure until the
            // read says it did not.
            readGeneration += 1
            let generation = readGeneration
            await readRequestStates()
            guard await service.isCurrentOwner(read.owner),
                  let fresh = reconciliationAnswer(
                      for: gap.seasonId, tmdbId: tmdbId, owner: read.owner, generation: generation
                  ) else {
                requestError = message
                return
            }
            // A failed read keeps the answer from before the toggle, which
            // still offers it the other way round.
            guard fresh.answer.followableTmdbId == tmdbId else {
                // The request closed meanwhile: nothing is left to follow,
                // so whatever happened to the toggle no longer matters.
                // Its `none` says nothing of it, so nothing is published.
                return
            }
            guard fresh.answer.following == follow else {
                requestError = message
                return
            }
            // It landed: confirm it like any other toggle, on every season
            // the request covers, whether or not their own reads answered.
            setFollowing(follow, forTitle: tmdbId)
            readGeneration += 1
            // Not sent again for the title's full state: by now its open
            // request may be another one the viewer never chose to follow.
            // Request screens that never cached the title catch up on load.
            await publishFollow(follow, tmdbId: tmdbId, answered: nil, owner: read.owner)
            return
        }
        // Every season the same request covers changed with it, whether or
        // not the reads below answer. Reads begun before the change may
        // answer from the state before, so they are not applied.
        setFollowing(follow, forTitle: tmdbId)
        readGeneration += 1
        // Another profile acts now: the request screens and the reads
        // would be its own.
        guard await service.isCurrentOwner(read.owner) else { return }
        await publishFollow(follow, tmdbId: tmdbId, answered: answered, owner: read.owner)
        guard await service.isCurrentOwner(read.owner) else { return }
        await readRequestStates()
    }

    /// A follow toggled on another screen (the request page): the seasons
    /// its request covers show it at once, then every loaded season is read
    /// again. Skipped while this page's own request sends (its reads follow)
    /// and after a profile change cut one off; held while a follow sends,
    /// like any request change, until the follow settles.
    func applyTitleState(_ update: RequestTitleStateUpdate) async {
        guard update.mediaType == .series, let seriesTmdbId, update.tmdbId == seriesTmdbId,
              update != publishedTitleState else { return }
        if isFollowSending {
            isReloadHeldForFollow = true
            return
        }
        guard !isSending, !isUnconfirmedForGood else { return }
        if let following = update.request.following {
            setFollowing(following, forTitle: update.tmdbId)
        }
        readGeneration += 1
        await readRequestStates()
    }

    /// The answer that settles a toggle whose own answer was lost: the
    /// tapped season's, if its read in `generation` answered; else another
    /// season's that answered in `generation` and covers the same request
    /// (one follow covers the whole title); else the tapped season's last
    /// answer. Only answers for `owner` count.
    private func reconciliationAnswer(
        for seasonId: String, tmdbId: Int, owner: CapturedOrdinaryRequestAuth, generation: Int
    ) -> EpisodeGapSeasonRead? {
        func isFresh(_ id: String) -> Bool { answeredGenerations[id] == generation }
        let tapped = seasonRequests[seasonId].flatMap { $0.owner.sameCredentialIdentity(as: owner) ? $0 : nil }
        if tapped != nil, isFresh(seasonId) { return tapped }
        let sibling = seasonRequests.keys.sorted().lazy
            .filter { $0 != seasonId && isFresh($0) }
            .compactMap { self.seasonRequests[$0] }
            .first { $0.owner.sameCredentialIdentity(as: owner) && $0.answer.followableTmdbId == tmdbId }
        return sibling ?? tapped
    }

    private func setFollowing(_ following: Bool, forTitle tmdbId: Int) {
        for (id, read) in seasonRequests where read.answer.followableTmdbId == tmdbId {
            var answer = read.answer
            answer.following = following
            seasonRequests[id] = EpisodeGapSeasonRead(answer: answer, owner: read.owner)
        }
    }

    /// Tells the request screens about this page's toggle, as the request
    /// page does: with the state the follow answered, else the title's
    /// state as they know it, now (un)followed. When they know nothing of
    /// the title, nothing is told.
    private func publishFollow(
        _ follow: Bool, tmdbId: Int, answered: RequestState?, owner: CapturedOrdinaryRequestAuth
    ) async {
        guard await service.isCurrentOwner(owner) else { return }
        var known = answered
        if known == nil {
            known = await service.titleState(tmdbId, owner)
            // The profile may have changed during the lookup.
            guard await service.isCurrentOwner(owner) else { return }
        }
        guard var state = known else { return }
        state.following = follow
        let update = RequestTitleStateUpdate(mediaType: .series, tmdbId: tmdbId, request: state)
        publishedTitleState = update
        RequestsEventBus.shared.publishTitleState(update)
    }

    /// Reads every loaded season's request state again, for a request
    /// changed elsewhere. Skipped while this page's own request sends (its
    /// reads follow) and after a profile change cut one off; held while a
    /// follow sends (its reads settle a follow whose answer was lost) until
    /// the follow settles.
    func reloadRequestStates() async {
        if isFollowSending { isReloadHeldForFollow = true }
        guard !isSending, !isFollowSending, !isUnconfirmedForGood else { return }
        outdateSeasonAnswers()
        await readRequestStates()
    }

    /// Whether a request update concerns this page's title, other than the
    /// echo of the request it sent itself.
    func concerns(_ record: MediaRequest?) -> Bool {
        isForTitle(record) && record != publishedRequest
    }

    /// Whether a request removal concerns this page's title.
    func concernsRemoval(_ record: MediaRequest?) -> Bool {
        isForTitle(record)
    }

    private func isForTitle(_ record: MediaRequest?) -> Bool {
        guard let record, let seriesTmdbId else { return false }
        return record.mediaType == .series && record.tmdbId == seriesTmdbId
    }

    /// The server refused the request itself: a 4xx other than 401, 408,
    /// 409 (a request for the title made meanwhile) and 429. After those,
    /// as after a 5xx or a network failure, the read that follows decides.
    private static func isRefusal(_ error: Error) -> Bool {
        let status: Int?
        switch error {
        case APIv2Error.problem(let problem): status = problem.status
        case APIv2Error.httpStatus(let code): status = code
        case let error as HTTPError: status = error.statusCode
        default: status = nil
        }
        guard let status else { return false }
        return (400..<500).contains(status) && ![401, 408, 409, 429].contains(status)
    }

    func clearRequestError() {
        requestError = nil
    }

    /// A request is starting or has ended: every answer so far may be out
    /// of date, and reads still under way are not applied.
    private func outdateSeasonAnswers() {
        readGeneration += 1
        staleSeasons.formUnion(seasonRequests.keys)
    }

    /// Reads the request state of each loaded season (or only `seasonId`)
    /// that has a missing card: `first` before the others, which go at most
    /// `maxConcurrentReads` at a time (each read queries the whole series). A season never read
    /// successfully (failure or 404) offers nothing; a failed re-read keeps
    /// the last answer, without its offer if a request outdated it. The
    /// reads are authoritative: any answer settles an unconfirmed request,
    /// and only reads that all fail keep it held.
    private func readRequestStates(only seasonId: String? = nil, first: String? = nil) async {
        let ids = seasons.compactMap { id, season -> String? in
            guard seasonId == nil || id == seasonId,
                  let number = season.episodes.first?.seasonNumber,
                  !EpisodeGapRules.split(season.episodes, listed: listedEpisodes[number] ?? []).missing.isEmpty
            else { return nil }
            return id
        }
        guard !ids.isEmpty else { return }
        // The requests probe may still be running when the page opens.
        if !requests.isResolved { await requests.refresh() }
        // A caller that left while it was asked starts no reads.
        guard !Task.isCancelled, requests.missingSeasonsRequestable else { return }
        var queue = ids.sorted()
        if let first, let index = queue.firstIndex(of: first) {
            queue.remove(at: index)
            await readRequestState(first).value
        }
        // Each lane reads its share of the rest in turn.
        let rest = queue
        let lanes = (0..<min(Self.maxConcurrentReads, rest.count)).map { lane in
            Task { @MainActor in
                for index in stride(from: lane, to: rest.count, by: Self.maxConcurrentReads) {
                    await self.readRequestState(rest[index]).value
                }
            }
        }
        for lane in lanes { await lane.value }
    }

    private static let maxConcurrentReads = 4

    /// The read of `seasonId`'s request state for the current generation,
    /// started unless one is already under way.
    private func readRequestState(_ seasonId: String) -> Task<Void, Never> {
        if let read = seasonReads[seasonId], read.generation == readGeneration { return read.task }
        let generation = readGeneration
        let libraryId = seasons[seasonId]?.libraryId
        let task = Task { [service] in
            let answer = try? await service.requestState(seasonId, libraryId)
            self.apply(answer, for: seasonId, generation: generation)
        }
        seasonReads[seasonId] = (generation, task)
        return task
    }

    private func apply(_ answer: EpisodeGapSeasonRead?, for seasonId: String, generation: Int) {
        if seasonReads[seasonId]?.generation == generation { seasonReads[seasonId] = nil }
        guard generation == readGeneration, let answer else { return }
        seasonRequests[seasonId] = answer
        answeredGenerations[seasonId] = generation
        staleSeasons.remove(seasonId)
        if !isSending, !isUnconfirmedForGood {
            isUnconfirmed = false
        }
    }
}

/// When Apple TV's rail stops moving focus back to a run's stack after the
/// run was folded from its end card. The retry itself ends once focus has
/// held on the stack: found there by two checks in a row.
enum EpisodeGapFoldFocus {
    /// Whether focus has held on the stack after `checksOnTarget` checks in
    /// a row found it there. One is not enough: the engine drops some
    /// writes after reporting them.
    static func isHeld(checksOnTarget: Int) -> Bool {
        checksOnTarget >= 2
    }

    /// Whether a focus move from `oldId` to `newId` ends the retry.
    /// `checksOnTarget` counts the checks in a row that found focus on the
    /// stack (`target`) since the last write there.
    /// - focus reached the stack: the engine may still drop the write that
    ///   put it there, so keep watching;
    /// - focus left the stack before it held: the engine dropped the
    ///   retry's write and reverted it (to nothing or a neighbour), so keep
    ///   trying;
    /// - focus left the stack after it held: the viewer moved on, so stop;
    /// - focus left a card no longer in the rail (the removed end card) or
    ///   came from nowhere: the engine's move, so keep trying;
    /// - focus left a card still in the rail, for another card or for
    ///   outside the rail: the viewer moved on, so stop.
    static func ends(
        from oldId: String?, to newId: String?, target: String, checksOnTarget: Int,
        isInRail: (String) -> Bool
    ) -> Bool {
        guard newId != target, let oldId else { return false }
        return oldId == target ? isHeld(checksOnTarget: checksOnTarget) : isInRail(oldId)
    }
}
