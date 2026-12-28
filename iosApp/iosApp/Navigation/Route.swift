import Foundation

/// All navigable destinations in the Silo app.
enum Route: Hashable {
    // Auth flow
    case serverSetup
    case serverNeedsSetup

    // Main tabs
    case search
    case libraryCollection(libraryId: Int, collectionId: String, title: String?, kind: LibraryCollectionKind?, mediaScope: LibraryMediaScope? = nil)
    case itemDetail(
        contentId: String,
        tvSeed: TVItemDetailRouteSeed? = nil,
        libraryId: Int? = nil,
        seriesContext: SeriesDetailContext? = nil,
        /// The audiobook a book's page opens on; nil opens the one its Play
        /// button would.
        editionId: String? = nil
    )
    case personDetail(personId: String)
    /// A Home or library row opened as a full page.
    case sectionCatalog(SectionCatalogTarget)
    /// A movie box set: one TMDB collection's movies in one library. On
    /// iPhone and iPad it opens in the same bottom card as a title.
    case boxSet(id: String, libraryId: Int)
    #if os(tvOS)
    indirect case tvDetailPlayer(TVDetailPlayback)
    #endif
    /// `prefersLastUsedVersion` is the Continue Watching resume intent: pick
    /// the server's last-used file before the profile-wide quality
    /// preference. Audio and subtitle memory ride on the server's
    /// `effective_*` fields and need no extra flag.
    case player(
        contentId: String,
        startFromBeginning: Bool,
        resumePosition: Double?,
        prefersLastUsedVersion: Bool = false,
        libraryId: Int? = nil
    )
    case playerWithFile(
        contentId: String,
        fileId: Int,
        /// The viewer picked `fileId` in a version picker.
        pinsVersion: Bool = false,
        audioTrackIndex: Int?,
        subtitleTrackIndex: Int?,
        startFromBeginning: Bool,
        resumePosition: Double?,
        libraryId: Int? = nil
    )
    case favorites
    case watchlist
    case history
    case collections
    /// A personal collection. `title` heads its page when the opener knows it.
    case collectionDetail(collectionId: String, title: String? = nil)
    case settings
    case serverList
    /// Settings › Accounts: saved servers and their accounts (spec §4.5).
    case accounts
    #if os(tvOS)
    /// Settings › General › Not Interested.
    case notInterested
    #endif
    /// Change Account: every saved account, grouped by server (spec §4.1).
    case changeAccount

    /// The active party or the create/join hub.
    case watchParty

    /// Media-requests hub: discover carousels + search-to-request. Entry
    /// points (profile menu / tvOS profile dropdown) only render when
    /// `RequestsFeatureStore.shared.showsEntry`.
    case requestsHub

    /// TMDB title detail with the single server-state-computed request
    /// action. Titles already in the library route to `.itemDetail` instead.
    case requestDetail(mediaType: RequestMediaType, tmdbId: Int)

    /// The signed-in user's own request queue, bucketed by state.
    case myRequests

    /// Every title of one row of the server's Discover layout (its See all
    /// page). iOS and macOS only; tvOS shows the rows on its hub.
    case requestDiscoverRow(key: String, title: String)

    /// Offline playback of a completed download. Distinct from `.player`
    /// so the player reads the local file + stored manifest instead of
    /// starting a server session.
    case offlinePlayer(downloadId: String, contentId: String, startFromBeginning: Bool, resumePosition: Double?)

    /// Offline series browse, reached from the Downloads tab: a season /
    /// episode list scoped to downloaded content, rendered entirely from
    /// stored records + manifests (no network).
    case offlineSeriesBrowse(seriesId: String)

    /// Offline leaf detail for one downloaded movie or episode.
    case offlineDownloadDetail(downloadId: String)

    /// Every series this device auto-downloads, reached from the Downloads tab.
    case autoDownloads

    /// The calendar, from the profile menu while the tab bar has no room for it.
    case calendar

    /// The Live TV guide: the profile's scheduled channels. Entry points only
    /// render when `LiveTVFeatureStore.shared.isEnabled`.
    case liveTV

    /// A channel playing. The Mac pushes it; on iPhone, iPad and Apple TV
    /// `LiveTVStreamPlayer` shows its own player.
    case liveChannel(channelId: String)
}

/// The row behind a full section page, read from the catalog's `section`
/// source on the page it belongs to.
struct SectionCatalogTarget: Hashable {
    enum Scope: Hashable {
        case home
        case library(Int)
    }

    let scope: Scope
    let sectionId: String
    let title: String
    /// A mixed library's Movies or Series view keeps that type on the page.
    var mediaScope: LibraryMediaScope? = nil
    /// The section's title key, so the page shows its title in the language
    /// on screen when it appears and after a switch.
    var titleKey: String? = nil
    var titleArgs: [String: String]? = nil
    /// The row lists one collection's titles, so the page can shuffle it. Not
    /// set for a row of books: a shuffle plays movies and episodes.
    var isCollection: Bool = false

    func displayTitle(in locale: Locale) -> String {
        AppLanguage.serverText(title, key: titleKey, args: titleArgs, language: AppLanguage.language(of: locale))
    }
}

extension SectionCatalogTarget {
    init(_ section: ResolvedSection, scope: Scope, mediaScope: LibraryMediaScope? = nil) {
        self.init(
            scope: scope, sectionId: section.id, title: section.title, mediaScope: mediaScope,
            titleKey: section.titleKey, titleArgs: section.titleArgs,
            isCollection: section.sectionType == ResolvedSection.collectionType
                && !section.holdsOnlyBooks
        )
    }
}

/// Card metadata that lets tvOS paint a branded detail frame before the
/// authoritative item response arrives. Series selection lives on the route.
/// Playback, personal state, selectors, and actions still wait for `ItemDetail`.
struct TVItemDetailRouteSeed: Hashable {
    let mediaType: String
    let title: String
    let year: Int?
    let overview: String?
    let runtime: Int?
    let contentRating: String?
    let genre: String?
    let logoUrl: String?
    let posterUrl: String?
    let posterThumbhash: String?
    let backdropUrl: String?
    let backdropThumbhash: String?
    /// Identifies whether the loading frame's backdrop is an episode still.
    let backdropIsEpisodeStill: Bool?
    /// Set only for episode seeds.
    let episodeWatchState: EpisodeWatchState?

    init(_ item: SectionItem) {
        mediaType = item.type
        title = item.title
        year = item.year
        overview = item.overview
        runtime = item.runtime
        contentRating = item.contentRating
        genre = item.genres?.first
        logoUrl = item.logoUrl
        posterUrl = item.posterUrl
        posterThumbhash = item.posterThumbhash
        // An episode opens on its series page, so the frame shows the series
        // backdrop when the card carries it rather than the episode still.
        if let seriesBackdrop = item.episodeSeriesBackdrop {
            backdropUrl = seriesBackdrop.url
            backdropThumbhash = seriesBackdrop.thumbhash
            backdropIsEpisodeStill = false
        } else {
            backdropUrl = item.backdropUrl
            backdropThumbhash = item.backdropThumbhash
            backdropIsEpisodeStill = item.backdropIsEpisodeStill
        }
        episodeWatchState = item.isEpisodeItem ? EpisodeWatchState(sectionItem: item) : nil
    }

    init(_ item: BrowseItem) {
        mediaType = item.type
        title = item.title
        year = item.year
        overview = item.overview
        runtime = item.runtime
        contentRating = item.contentRating
        genre = item.genres?.first
        logoUrl = nil
        posterUrl = item.posterUrl
        posterThumbhash = item.posterThumbhash
        // An episode opens on its series page, so the frame shows the series
        // backdrop when the card carries it rather than the episode still.
        if let seriesBackdrop = item.episodeSeriesBackdrop {
            backdropUrl = seriesBackdrop.url
            backdropThumbhash = seriesBackdrop.thumbhash
            backdropIsEpisodeStill = false
        } else {
            backdropUrl = item.backdropUrl
            backdropThumbhash = item.backdropThumbhash
            backdropIsEpisodeStill = item.backdropIsEpisodeStill
        }
        episodeWatchState = item.isEpisodeItem ? EpisodeWatchState(browseItem: item) : nil
    }

    /// Continue Watching episodes open their parent Series. Keep the immediate
    /// title/logo, but do not promote episode metadata into the Series frame.
    fileprivate init(parentSeriesFrom episode: SectionItem) {
        let seriesTitle = episode.seriesTitle?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        mediaType = "series"
        title = seriesTitle.flatMap { $0.isEmpty ? nil : $0 } ?? episode.title
        year = nil
        overview = nil
        runtime = nil
        contentRating = nil
        genre = nil
        logoUrl = episode.logoUrl
        // A server with `episode_parent_artwork` puts the series' own art on
        // the episode card, so the frame can show it before detail loads.
        let seriesPoster = episode.seriesPosterUrl.flatMap { $0.isEmpty ? nil : $0 }
        posterUrl = seriesPoster ?? episode.posterUrl
        posterThumbhash = seriesPoster != nil ? episode.seriesPosterThumbhash : episode.posterThumbhash
        backdropUrl = episode.episodeSeriesBackdrop?.url
        backdropThumbhash = episode.episodeSeriesBackdrop?.thumbhash
        backdropIsEpisodeStill = episode.episodeSeriesBackdrop == nil ? nil : false
        episodeWatchState = nil
    }
}

extension Route {
    /// Section cards carry the same Series selection on every platform.
    /// tvOS additionally uses card artwork to paint its loading frame.
    static func itemDetail(
        destinationContentId: String,
        sectionItem: SectionItem,
        libraryId: Int? = nil
    ) -> Route {
        let context = SeriesDetailContext(item: sectionItem)
        let isSeriesLink = context?.seriesContentId == destinationContentId
        let isEpisodeLink = context != nil && destinationContentId == sectionItem.contentId
        let entryContext = isSeriesLink || isEpisodeLink ? context : nil
        // An audiobook that is an edition opens its book.
        let title = sectionItem.identity
        let opensOwnPage = entryContext == nil && destinationContentId == sectionItem.contentId
        let resolvedID = entryContext?.seriesContentId ?? (opensOwnPage ? title.pageId : destinationContentId)
        #if os(tvOS)
        // An entry context means the card links to its parent Series.
        let seed: TVItemDetailRouteSeed? = entryContext == nil
            ? TVItemDetailRouteSeed(sectionItem)
            : TVItemDetailRouteSeed(parentSeriesFrom: sectionItem)
        #else
        let seed: TVItemDetailRouteSeed? = nil
        #endif
        return .itemDetail(
            contentId: resolvedID, tvSeed: seed, libraryId: libraryId,
            seriesContext: entryContext, editionId: opensOwnPage ? title.pageEditionId : nil
        )
    }

    /// The box set page, or nil when the server named a library the app
    /// cannot address.
    static func boxSet(_ boxSet: CatalogBoxSet) -> Route? {
        boxSet.appLibraryId.map { .boxSet(id: boxSet.id, libraryId: $0) }
    }

    /// Builds the platform-appropriate route from a catalog card. The seed is
    /// display-only and is ignored entirely on iOS/macOS.
    static func itemDetail(browseItem: BrowseItem, libraryId: Int? = nil) -> Route {
        // An episode card (a search result) opens its Series on that episode,
        // as Home's episode cards do, without first loading the episode.
        let card = SectionItem(browseItem: browseItem)
        if SeriesDetailContext(item: card) != nil {
            return itemDetail(destinationContentId: browseItem.contentId, sectionItem: card, libraryId: libraryId)
        }
        let title = browseItem.identity
        #if os(tvOS)
        return .itemDetail(
            contentId: title.pageId,
            tvSeed: TVItemDetailRouteSeed(browseItem),
            libraryId: libraryId,
            editionId: title.pageEditionId
        )
        #else
        return .itemDetail(contentId: title.pageId, libraryId: libraryId, editionId: title.pageEditionId)
        #endif
    }
}
